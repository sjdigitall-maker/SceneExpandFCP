#!/usr/bin/env python3
"""
SceneExpand Local Apple Silicon Outpainting Worker.

Runs locally on macOS (Apple Silicon MPS GPU via PyTorch/Diffusers, with CPU fallback)
and exposes a simple HTTP endpoint used by the Final Cut Pro FxPlug 4 plugin:
  GET  /health       -> status, device, loaded model
  POST /v1/outpaint  -> takes base64 source frame + white-on-black mask, returns expanded PNG
"""

import base64
import io
import os
import threading
from typing import Optional

import numpy as np
from fastapi import FastAPI, HTTPException
from PIL import Image, ImageFilter
from pydantic import BaseModel, Field

DEFAULT_MODEL = os.environ.get(
    "SCENE_EXPAND_MODEL",
    "diffusers/stable-diffusion-xl-1.0-inpainting-0.1",
)
HOST = os.environ.get("SCENE_EXPAND_HOST", "127.0.0.1")
PORT = int(os.environ.get("SCENE_EXPAND_PORT", "48912"))

app = FastAPI(title="SceneExpand Local Worker", version="1.0.0")

_pipeline_lock = threading.Lock()
_pipeline = None
_loaded_model_id: Optional[str] = None
_device_name: str = "uninitialized"


class OutpaintPayload(BaseModel):
    image_base64: str
    mask_base64: str
    prompt: str = Field(
        default="seamless natural continuation of the surrounding room and lighting, photorealistic"
    )
    negative_prompt: str = Field(
        default="black bars, letterbox, border, frame, watermark, text, blurry seam"
    )
    seed: int = 42
    steps: int = Field(default=25, ge=4, le=60)
    guidance_scale: float = Field(default=7.5, ge=1.0, le=15.0)
    width: int = 1080
    height: int = 1920
    model_id: Optional[str] = None


def _select_device():
    import torch

    if torch.backends.mps.is_available():
        return "mps", torch.float16
    if torch.cuda.is_available():
        return "cuda", torch.float16
    return "cpu", torch.float32


def _get_pipeline(model_id: str):
    global _pipeline, _loaded_model_id, _device_name
    with _pipeline_lock:
        if _pipeline is not None and _loaded_model_id == model_id:
            return _pipeline

        from diffusers import AutoPipelineForInpainting

        device, dtype = _select_device()
        _device_name = device

        pipe = AutoPipelineForInpainting.from_pretrained(
            model_id,
            torch_dtype=dtype,
            variant="fp16" if dtype != "float32" else None,
        )
        pipe = pipe.to(device)
        if hasattr(pipe, "enable_attention_slicing"):
            pipe.enable_attention_slicing()

        _pipeline = pipe
        _loaded_model_id = model_id
        return _pipeline


def _prefill_masked_bars(image: Image.Image, mask: Image.Image) -> Image.Image:
    """
    Replaces pure-black letterbox/pillarbox regions with a soft edge-extended bleed
    from the nearest active video pixels before diffusion. This prevents dark halos
    and gives dramatically cleaner color continuity at the seam.
    """
    img_np = np.array(image.convert("RGB"), dtype=np.float32)
    mask_np = np.array(mask.convert("L"), dtype=np.float32) > 127.0
    h, w, _ = img_np.shape

    active_ys = np.where(~mask_np.all(axis=1))[0]
    active_xs = np.where(~mask_np.all(axis=0))[0]

    filled = img_np.copy()
    if len(active_ys) > 0:
        top_y, bot_y = int(active_ys[0]), int(active_ys[-1])
        if top_y > 0:
            filled[:top_y, :, :] = img_np[top_y : top_y + 1, :, :]
        if bot_y < h - 1:
            filled[bot_y + 1 :, :, :] = img_np[bot_y : bot_y + 1, :, :]
    if len(active_xs) > 0:
        left_x, right_x = int(active_xs[0]), int(active_xs[-1])
        if left_x > 0:
            filled[:, :left_x, :] = filled[:, left_x : left_x + 1, :]
        if right_x < w - 1:
            filled[:, right_x + 1 :, :] = filled[:, right_x : right_x + 1, :]

    blurred = Image.fromarray(np.clip(filled, 0, 255).astype(np.uint8)).filter(
        ImageFilter.GaussianBlur(radius=18)
    )
    blurred_np = np.array(blurred, dtype=np.float32)
    out = np.where(mask_np[:, :, None], blurred_np, img_np)
    return Image.fromarray(np.clip(out, 0, 255).astype(np.uint8))


def _fit_diffusion_size(width: int, height: int, max_side: int = 1024) -> tuple[int, int]:
    """Scales canvas to a diffusion-friendly resolution divisible by 8."""
    scale = min(1.0, max_side / float(max(width, height)))
    dw = max(256, int(round((width * scale) / 8.0)) * 8)
    dh = max(256, int(round((height * scale) / 8.0)) * 8)
    return dw, dh


@app.get("/health")
def health():
    device = _device_name
    if device == "uninitialized":
        try:
            device, _ = _select_device()
        except Exception:
            device = "cpu"
    return {
        "status": "ok",
        "device": device,
        "model_id": _loaded_model_id or DEFAULT_MODEL,
    }


@app.post("/v1/outpaint")
def outpaint(payload: OutpaintPayload):
    import torch

    try:
        src_bytes = base64.b64decode(payload.image_base64)
        mask_bytes = base64.b64decode(payload.mask_base64)
        src_img = Image.open(io.BytesIO(src_bytes)).convert("RGB")
        mask_img = Image.open(io.BytesIO(mask_bytes)).convert("L")
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"Invalid image/mask payload: {exc}")

    target_w = payload.width or src_img.width
    target_h = payload.height or src_img.height
    diff_w, diff_h = _fit_diffusion_size(target_w, target_h, max_side=1024)

    prefilled = _prefill_masked_bars(src_img, mask_img)
    diff_img = prefilled.resize((diff_w, diff_h), Image.Resampling.LANCZOS)
    diff_mask = mask_img.resize((diff_w, diff_h), Image.Resampling.NEAREST)
    # Feather mask slightly for smoother transition into the live video region.
    diff_mask = diff_mask.filter(ImageFilter.GaussianBlur(radius=4))

    model_id = payload.model_id or DEFAULT_MODEL
    pipe = _get_pipeline(model_id)

    generator_device = "cpu" if _device_name == "mps" else _device_name
    generator = torch.Generator(device=generator_device).manual_seed(int(payload.seed) % (2**31 - 1))

    result = pipe(
        prompt=payload.prompt,
        negative_prompt=payload.negative_prompt,
        image=diff_img,
        mask_image=diff_mask,
        width=diff_w,
        height=diff_h,
        num_inference_steps=payload.steps,
        guidance_scale=payload.guidance_scale,
        strength=0.99,
        generator=generator,
    ).images[0]

    # Upscale expanded plate back to exact timeline resolution and preserve original active pixels.
    expanded_full = result.resize((target_w, target_h), Image.Resampling.LANCZOS)
    src_full = src_img.resize((target_w, target_h), Image.Resampling.LANCZOS)
    soft_mask = mask_img.resize((target_w, target_h), Image.Resampling.BILINEAR).filter(
        ImageFilter.GaussianBlur(radius=6)
    )
    blended = Image.composite(expanded_full, src_full, soft_mask)

    buf = io.BytesIO()
    blended.save(buf, format="PNG")
    return {
        "image_base64": base64.b64encode(buf.getvalue()).decode("ascii"),
        "width": target_w,
        "height": target_h,
        "model_id": model_id,
    }


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host=HOST, port=PORT)
