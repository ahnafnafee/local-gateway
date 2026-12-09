"""Serve the pinned OXR recognition checkpoint through a local chat endpoint."""

import argparse
import base64
import binascii
from contextlib import asynccontextmanager
from hmac import compare_digest
from io import BytesIO
import json
import logging
from pathlib import Path
from threading import Lock, Thread
from time import time
from uuid import uuid4

import torch
import uvicorn
from fastapi import Depends, FastAPI, Header, HTTPException
from fastapi.responses import StreamingResponse
from PIL import Image, ImageOps
from pydantic import BaseModel, Field
from transformers import GenerationConfig, TextIteratorStreamer

from model.modeling_oxr import OXR

MODEL = "oxr-1.0"
CONTEXT = 8192
MODEL_PATH = Path(__file__).with_name("model")
MAX_IMAGE_BYTES = 16 * 1024 * 1024
GENERATION_LOCK = Lock()


class Message(BaseModel):
    role: str
    content: str | list[dict]


class CompletionRequest(BaseModel):
    model: str
    messages: list[Message] = Field(min_length=1)
    max_tokens: int | None = Field(default=None, gt=0, le=4096)
    max_completion_tokens: int | None = Field(default=None, gt=0, le=4096)
    temperature: float = Field(default=0, ge=0, le=2)
    top_p: float = Field(default=1, gt=0, le=1)
    stream: bool = False


class OXRStreamer(TextIteratorStreamer):
    # OXR calls manual_end after the inner Transformers model calls end.
    def manual_end(self):
        pass


def read_image(url):
    if not isinstance(url, str):
        raise ValueError("image_url.url must be an inline image data URL.")
    media_type, _, encoded = url.partition(",")
    if (
        not media_type.startswith("data:image/")
        or not media_type.endswith(";base64")
        or len(encoded) > 4 * ((MAX_IMAGE_BYTES + 2) // 3)
    ):
        raise ValueError("Use a base64 image data URL up to 16 MiB.")
    try:
        with Image.open(BytesIO(base64.b64decode(encoded, validate=True))) as image:
            return ImageOps.exif_transpose(image).convert("RGB")
    except (binascii.Error, ValueError, OSError, Image.DecompressionBombError) as exc:
        raise ValueError("Invalid image data.") from exc


def prepare_messages(messages):
    prepared = []
    image_count = 0
    for message in messages:
        if isinstance(message.content, str):
            prepared.append(message.model_dump())
            continue
        content = []
        for part in message.content:
            if part.get("type") == "text" and isinstance(part.get("text"), str):
                content.append({"type": "text", "text": part["text"]})
            elif part.get("type") == "image_url" and isinstance(part.get("image_url"), dict):
                image_count += 1
                if image_count > 1:
                    raise ValueError("OXR accepts one image per request.")
                content.append({"type": "image", "image": read_image(part["image_url"].get("url"))})
            else:
                raise ValueError("Send text or an image_url content part.")
        prepared.append({"role": message.role, "content": content})
    return prepared


@asynccontextmanager
async def load_model(app):
    torch.set_num_threads(8)
    use_cuda = torch.cuda.is_available() and torch.cuda.is_bf16_supported()
    device = torch.device("cuda" if use_cuda else "cpu")
    dtype = torch.bfloat16 if use_cuda else torch.float32
    app.state.engine = OXR.from_pretrained(MODEL_PATH, local_files_only=True, dtype=dtype).to(device).eval()
    app.state.eos_tokens = GenerationConfig.from_pretrained(MODEL_PATH, local_files_only=True).eos_token_id
    logging.getLogger("uvicorn.error").info("OXR loaded on %s", device)
    yield


app = FastAPI(lifespan=load_model, docs_url=None, redoc_url=None, openapi_url=None)


def authenticate(authorization: str = Header(default="")):
    if not compare_digest(authorization.encode(), b"Bearer " + app.state.api_key):
        raise HTTPException(401, "Invalid API key.")


@app.get("/v1/models", dependencies=[Depends(authenticate)])
def models():
    return {"object": "list", "data": [{"id": MODEL, "object": "model", "owned_by": "local"}]}


@app.post("/v1/chat/completions", dependencies=[Depends(authenticate)])
def complete(request: CompletionRequest):
    if request.model != MODEL:
        raise HTTPException(404, "Unknown model.")

    engine = app.state.engine
    eos_tokens = app.state.eos_tokens
    try:
        inputs, pixels, grid = engine.preprocess_inputs(prepare_messages(request.messages))
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc

    prompt_tokens = inputs.shape[-1]
    max_tokens = request.max_completion_tokens or request.max_tokens or min(2048, CONTEXT - prompt_tokens)
    if max_tokens < 1 or prompt_tokens + max_tokens > CONTEXT:
        raise HTTPException(400, f"OXR supports up to {CONTEXT} prompt and completion tokens combined.")

    sampling = {}
    if request.temperature > 0:
        sampling = {"temperature": request.temperature, "top_p": request.top_p}

    def generate(**options):
        with GENERATION_LOCK, torch.inference_mode():
            output = engine.generate(
                inputs=inputs.to(engine.device),
                pixel_values=pixels.to(device=engine.device, dtype=engine.dtype) if pixels is not None else None,
                grid_thws=grid.to(engine.device) if grid is not None else None,
                max_new_tokens=max_tokens,
                use_cache=True,
                do_sample=bool(sampling),
                eos_token_id=eos_tokens,
                **sampling,
                **options,
            )
            return output[0]

    response = {"id": f"chatcmpl-{uuid4().hex}", "created": int(time()), "model": MODEL}

    def finish_reason(output):
        return "stop" if output[-1].item() in eos_tokens or len(output) < max_tokens else "length"

    if not request.stream:
        output = generate()
        return {
            **response, "object": "chat.completion",
            "choices": [{
                "index": 0, "finish_reason": finish_reason(output),
                "message": {"role": "assistant", "content": engine.text_tokenizer.decode(output, skip_special_tokens=True)},
            }],
            "usage": {
                "prompt_tokens": prompt_tokens,
                "completion_tokens": len(output),
                "total_tokens": prompt_tokens + len(output),
            },
        }

    def stream():
        streamer = OXRStreamer(engine.text_tokenizer, skip_prompt=True, skip_special_tokens=True)
        outcome = []

        def produce():
            try:
                outcome.append(finish_reason(generate(streamer=streamer)))
            except Exception:
                logging.getLogger("uvicorn.error").exception("OXR generation failed")
                streamer.end()

        def chunk(delta, reason=None):
            payload = {
                **response, "object": "chat.completion.chunk",
                "choices": [{"index": 0, "delta": delta, "finish_reason": reason}],
            }
            return f"data: {json.dumps(payload)}\n\n"

        worker = Thread(target=produce, daemon=True)
        worker.start()
        yield chunk({"role": "assistant"})
        for piece in streamer:
            if piece:
                yield chunk({"content": piece})
        worker.join()
        if outcome:
            yield chunk({}, outcome[0])
        else:
            yield 'data: {"error":{"message":"OXR generation failed","type":"server_error"}}\n\n'
        yield "data: [DONE]\n\n"

    return StreamingResponse(stream(), media_type="text/event-stream")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--api-key-file", type=Path, required=True)
    args = parser.parse_args()
    app.state.api_key = args.api_key_file.read_bytes().strip()
    if not app.state.api_key:
        parser.error("The API key file is empty.")
    uvicorn.run(app, host="127.0.0.1", port=args.port, access_log=False)
