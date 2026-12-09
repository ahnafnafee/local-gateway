# Local LiteLLM gateway

The Windows gateway runs at `http://127.0.0.1:4001/v1` and loads one inference backend at a time on the RTX 3080. The model name in each API request selects the backend.

```powershell
local-gateway start
local-gateway start oxr-1.0
local-gateway status
local-gateway stop oxr-1.0
local-gateway start paddleocr-vl-1.8
local-gateway stop paddleocr-vl-1.8
```

Use `pwsh -File .\cyber-frost-35b\Local-Gateway.ps1` with the same arguments when the command is outside your PATH. `local-gateway stop` without a model shuts down the proxy and its backends.

## OCR requests

Send a text prompt and an inline base64 `image_url` to `POST /v1/chat/completions`. Authenticate with the bearer key in `%LOCALAPPDATA%\CyberFrost35B\gateway-key.txt`, which the gateway creates on first launch.

| Model ID | Text prompt | Backend port |
| --- | --- | --- |
| `oxr-1.0` | `Recognize the content of the image.` | 8198 |
| `paddleocr-vl-1.8` | `OCR:` | 8197 |

## Local runtime

The launchers expect the directory layout in [the backend registry](cyber-frost-35b/local-backends.json). Keep machine-specific runtime files in the paths that registry specifies.

- The proxy uses LiteLLM in `cyber-frost-35b/gateway-venv313`. The GGUF backends use the CUDA-enabled llama.cpp build in `cyber-frost-35b/llama`.
- PaddleOCR uses the BF16 model and vision projector from [PaddleOCR-VL-1.8-GGUF](https://huggingface.co/PaddlePaddle/PaddleOCR-VL-1.8-GGUF/tree/160d75aebaf1c56c6bd3b8b195e14d2a2b9b52a2) in `paddleocr-vl-1.8/model`.
- OXR uses the [OXR-1.0 checkpoint and model code](https://huggingface.co/SoMarkAI/OXR-1.0/tree/5dee44e7086f92eb48b21889cd2fb8c4b663b94e) in `oxr-1.0/model`. Its Python 3.12 environment in `oxr-1.0/venv` uses PyTorch 2.11.0 and Torchvision 0.26.0 for CUDA 13.0, Transformers 5.13.1, Pillow, FastAPI, and Uvicorn.
