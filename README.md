# ComfyUI RunPod template with auto model download

## 1. Host the two files publicly
Put `setup.sh` and your models JSON somewhere with a **raw** public URL:
a public GitHub repo, a public Gist, or a Hugging Face repo.
(A private repo's raw URL won't work from the pod.)

Example raw URLs:
- `https://raw.githubusercontent.com/<you>/<repo>/main/setup.sh`
- `https://raw.githubusercontent.com/<you>/<repo>/main/models.json`

Never put tokens inside the JSON; use RunPod secrets (step 3).

## 2. Create the template
RunPod console → **My Templates → New Template**

| Field | Value |
|---|---|
| Type | Pod |
| Container Image | `runpod/pytorch:<latest tag from the list>` (CUDA 12.x) |
| Container Start Command | `bash -c "curl -fsSL https://raw.githubusercontent.com/<you>/<repo>/main/setup.sh -o /setup.sh && bash /setup.sh"` |
| Container Disk | 20 GB |
| Volume Disk | big enough for your models (or attach a Network Volume) |
| Volume Mount Path | `/workspace` |
| Expose HTTP Ports | `8188,8888` |
| Expose TCP Ports | `22` |

## 3. Environment variables
| Key | Value |
|---|---|
| `MODELS_JSON_URL` | raw URL of your models JSON |
| `HF_TOKEN` | `{{ RUNPOD_SECRET_hf_token }}` (create the secret under **Secrets**) |
| `CIVITAI_TOKEN` | `{{ RUNPOD_SECRET_civitai_token }}` |
| `COMFY_ARGS` | optional, e.g. `--preview-method auto` |
| `UPDATE_COMFY` | optional, `true` to update ComfyUI on every start |

## 4. Deploy
Deploy a pod from the template. First start installs ComfyUI and downloads
everything (can take a while for big models). Watch progress in JupyterLab
(port 8888) or the web terminal:

    tail -f /workspace/provision.log

When it says `===== Ready =====`, open port **8188**.

With a Network Volume, later pods skip everything already downloaded and
start in a minute or two. To add a model, edit the JSON and restart the pod.

## Accepted JSON formats
1. List form (recommended):
   ```json
   {"models": [{"url": "...", "dir": "checkpoints", "filename": "x.safetensors"}]}
   ```
   `dir` = folder under `ComfyUI/models/` (checkpoints, loras, vae, unet,
   diffusion_models, text_encoders, clip_vision, upscale_models, controlnet...).
   `filename` is optional for Hugging Face links, but **set it for Civitai**
   so restarts can skip the file.
2. Grouped by folder:
   ```json
   {"checkpoints": ["https://..."], "loras": [{"url": "...", "filename": "..."}]}
   ```
3. A ComfyUI workflow export: model links that ComfyUI embeds in the
   workflow (`properties.models` with `url` + `directory`) are picked up
   automatically. Workflows without those embedded links contain only
   file names, so they need format 1 or 2.

## Troubleshooting
- `FAILED` + 401/403 on Hugging Face: accept the model's licence on its HF page and check `HF_TOKEN`.
- Civitai `FAILED`: check `CIVITAI_TOKEN`.
- ComfyUI not opening: `tail -50 /workspace/comfyui.log`.
