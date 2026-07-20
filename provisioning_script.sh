#!/bin/bash
set -euo pipefail

### Configuration ###
WORKSPACE_DIR="${WORKSPACE:-/workspace}"
COMFYUI_DIR="${COMFYUI_DIR:-${WORKSPACE_DIR}/ComfyUI}"
MODELS_DIR="${MODELS_DIR:-${COMFYUI_DIR}/models}"
WORKFLOW_DIR="${WORKFLOW_DIR:-${COMFYUI_DIR}/user/default/workflows}"
CUSTOM_NODES_DIR="${CUSTOM_NODES_DIR:-${COMFYUI_DIR}/custom_nodes}"
API_PAYLOAD_DIR="${API_PAYLOAD_DIR:-/opt/comfyui-api-wrapper/payloads}"
HF_SEMAPHORE_DIR="${WORKSPACE_DIR}/hf_download_sem_$$"

# ¡OPTIMIZADO! Descargas simultáneas en paralelo para exprimir tus 2100 MB/s
HF_MAX_PARALLEL="${HF_MAX_PARALLEL:-4}"

# Hugging Face token
HF_TOKEN="${HF_TOKEN:-${HUGGING_FACE_HUB_TOKEN:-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}}"
HF_HOME="${HF_HOME:-${WORKSPACE_DIR}/.cache/huggingface}"
HF_HUB_ENABLE_HF_TRANSFER="${HF_HUB_ENABLE_HF_TRANSFER:-1}"
HF_XET_HIGH_PERFORMANCE="${HF_XET_HIGH_PERFORMANCE:-1}"
export HF_TOKEN HF_HOME HF_HUB_ENABLE_HF_TRANSFER HF_XET_HIGH_PERFORMANCE

# Configuración de descargas (4B y Qwen 4B desactivados por petición)
UPDATE_COMFYUI="${UPDATE_COMFYUI:-1}"
INSTALL_COMFYUI_MANAGER="${INSTALL_COMFYUI_MANAGER:-1}"
DOWNLOAD_IDEOGRAM4="${DOWNLOAD_IDEOGRAM4:-1}"
DOWNLOAD_IDEOGRAM4_UNCONDITIONAL="${DOWNLOAD_IDEOGRAM4_UNCONDITIONAL:-0}"
DOWNLOAD_IDEOGRAM_NVFP4="${DOWNLOAD_IDEOGRAM_NVFP4:-0}"

# Desactivados componentes 4B estándar
DOWNLOAD_FLUX2_KLEIN="0"
DOWNLOAD_FLUX2_KLEIN_FP8="0"

# Activado ecosistema 9B y Adonis
DOWNLOAD_ADONIS_FLUX2KLEIN="${DOWNLOAD_ADONIS_FLUX2KLEIN:-1}"
DOWNLOAD_FLUX2_KLEIN_9B="0" # Desactivado el 9B gigante normal
DOWNLOAD_FLUX2_KLEIN_9B_FP8="1" # Forzamos el FP8 optimizado

UPGRADE_TORCH_FOR_RTX50="${UPGRADE_TORCH_FOR_RTX50:-0}"

if [ -z "${COMFYUI_MEMORY_ARGS:-}" ]; then
  COMFYUI_MEMORY_ARGS="--cache-none --fast-disk --highvram --disable-auto-launch"
fi

CLI_ARGS="${CLI_ARGS:-$COMFYUI_MEMORY_ARGS}"
PYTORCH_CUDA_ALLOC_CONF="${PYTORCH_CUDA_ALLOC_CONF:-expandable_segments:True}"
export COMFYUI_MEMORY_ARGS CLI_ARGS PYTORCH_CUDA_ALLOC_CONF

# SeedVR2 queda activado por defecto. El token HF se conserva sin cambios.
INSTALL_SEEDVR2="${INSTALL_SEEDVR2:-1}"
DOWNLOAD_SEEDVR2_MODELS="${DOWNLOAD_SEEDVR2_MODELS:-1}"
SEEDVR2_REPO_URL="${SEEDVR2_REPO_URL:-https://github.com/numz/ComfyUI-SeedVR2_VideoUpscaler.git}"
SEEDVR2_DIR_NAME="${SEEDVR2_DIR_NAME:-seedvr2_videoupscaler}"
SEEDVR2_DIR="${CUSTOM_NODES_DIR}/${SEEDVR2_DIR_NAME}"

# Los errores de nodos opcionales pueden ignorarse; SeedVR2 se instala y valida de forma estricta.
SKIP_CUSTOM_NODE_ERRORS="${SKIP_CUSTOM_NODE_ERRORS:-1}"
REQUIRED_FREE_GB="${REQUIRED_FREE_GB:-60}"
HF_STAGING_DIR="${HF_STAGING_DIR:-${WORKSPACE_DIR}/.hf_downloads}"

WORKFLOW_URL_IDEOGRAM4="https://raw.githubusercontent.com/AcademiaSD/comfyui_AcademiaSD/main/example_workflows/AcademiaSD_Ideogram-4_v16_Inpaint.json"
WORKFLOW_FILE_IDEOGRAM4="${WORKFLOW_DIR}/AcademiaSD_Ideogram-4_v16_Inpaint.json"
WORKFLOW_URL_SEEDVR2="https://raw.githubusercontent.com/numz/ComfyUI-SeedVR2_VideoUpscaler/main/example_workflows/SeedVR2_HD_video_upscale.json"
WORKFLOW_FILE_SEEDVR2="${WORKFLOW_DIR}/SeedVR2_HD_video_upscale.json"

declare -a HF_MODELS=()
### End Configuration ###

log() {
  echo "[provision] $*"
}

script_cleanup() {
  rm -rf "$HF_SEMAPHORE_DIR"
}

script_error() {
  local exit_code=$?
  local line_number=$1
  echo "[ERROR] El script falló en la línea ${line_number} con código de salida ${exit_code}" | tee -a "${MODEL_LOG:-/var/log/portal/comfyui.log}" || true
}

trap script_cleanup EXIT
trap 'script_error $LINENO' ERR

# Motor de instalación ultrarrápido usando UV (Rust)
fast_pip() {
  if command -v uv &> /dev/null; then
    uv pip install --no-cache-dir "$@"
  else
    python -m pip install --no-cache-dir "$@"
  fi
}

fast_pip_uninstall() {
  if command -v uv &> /dev/null; then
    uv pip uninstall "$@"
  else
    python -m pip uninstall -y "$@"
  fi
}

main() {
  activate_python_env
  ensure_layout
  ensure_system_video_deps
  update_comfyui
  install_base_python_deps
  maybe_upgrade_torch_for_rtx50

  download_workflows
  install_custom_nodes
  validate_seedvr2_import

  build_model_list
  check_workspace_free_space
  download_all_hf_models
  write_comfyui_memory_launchers

  log "Provisioning completado: One-Node Flux.2 Klein 9B + SeedVR2 HD Video Upscale listos."
}

activate_python_env() {
  if [ -f /venv/main/bin/activate ]; then
    . /venv/main/bin/activate
  elif [ -f "${COMFYUI_DIR}/venv/bin/activate" ]; then
    . "${COMFYUI_DIR}/venv/bin/activate"
  fi
}

ensure_system_video_deps() {
  if command -v apt-get >/dev/null 2>&1 && [ "$(id -u)" -eq 0 ]; then
    log "Comprobando FFmpeg y librerías de vídeo del sistema..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y --no-install-recommends ffmpeg libgl1 libglib2.0-0
    rm -rf /var/lib/apt/lists/*
  fi

  if ! command -v ffmpeg >/dev/null 2>&1; then
    log "ERROR: FFmpeg no está disponible y es necesario para LoadVideo/SaveVideo."
    return 1
  fi
}

update_comfyui() {
  if [ "$UPDATE_COMFYUI" != "1" ] || [ ! -d "${COMFYUI_DIR}/.git" ]; then
    return 0
  fi

  log "Actualizando ComfyUI core..."
  set +e
  git -C "$COMFYUI_DIR" pull --ff-only
  local status=$?
  set -e

  if [ $status -ne 0 ]; then
    git -C "$COMFYUI_DIR" fetch --depth 1 origin
    git -C "$COMFYUI_DIR" reset --hard origin/HEAD
  fi

  if [ -f "${COMFYUI_DIR}/requirements.txt" ]; then
    fast_pip -r "${COMFYUI_DIR}/requirements.txt"
  fi
}

check_workspace_free_space() {
  if [ "${REQUIRED_FREE_GB}" = "0" ]; then return 0; fi
  local free_gb
  free_gb=$(df -BG "$WORKSPACE_DIR" | awk 'NR==2 {gsub(/G/, "", $4); print $4}')
  free_gb="${free_gb:-0}"
  if [ "$free_gb" -lt "$REQUIRED_FREE_GB" ]; then
    return 1
  fi
}

maybe_upgrade_torch_for_rtx50() {
  if [ "$UPGRADE_TORCH_FOR_RTX50" != "1" ]; then return 0; fi
  log "Actualizando PyTorch..."
  fast_pip --upgrade --index-url https://download.pytorch.org/whl/cu128 torch torchvision torchaudio
}

ensure_layout() {
  mkdir -p "$COMFYUI_DIR" "$CUSTOM_NODES_DIR" "$WORKFLOW_DIR" \
    "$MODELS_DIR/diffusion_models" "$MODELS_DIR/text_encoders" \
    "$MODELS_DIR/vae" "$MODELS_DIR/loras" "$MODELS_DIR/background_removal" \
    "$MODELS_DIR/SEEDVR2" "$HF_SEMAPHORE_DIR" "$HF_HOME" "$HF_STAGING_DIR"
}

install_base_python_deps() {
  log "Instalando dependencias críticas de Python..."
  if command -v uv &> /dev/null; then
    uv pip install --no-cache-dir --upgrade pip setuptools wheel
  else
    python -m pip install --no-cache-dir --upgrade pip setuptools wheel
  fi
  
  fast_pip --upgrade \
    huggingface_hub hf_transfer hf-xet gguf safetensors \
    accelerate transformers sentencepiece protobuf qwen-vl-utils rotary-embedding-torch
}

run_maybe_nonfatal() {
  local description="$1"
  shift
  if "$@"; then return 0; fi
  log "AVISO: falló ${description}."
  if [ "$SKIP_CUSTOM_NODE_ERRORS" = "1" ]; then return 0; fi
  return 1
}

clone_or_update() {
  local repo_url="$1"
  local dir_name="$2"
  local target_dir="${CUSTOM_NODES_DIR}/${dir_name}"

  if [ -d "${target_dir}/.git" ]; then
    git -C "$target_dir" remote set-url origin "$repo_url"
    git -C "$target_dir" fetch --depth 1 origin
    git -C "$target_dir" reset --hard FETCH_HEAD
  else
    if [ -e "$target_dir" ]; then
      mkdir -p "${COMFYUI_DIR}/custom_nodes_disabled"
      mv "$target_dir" "${COMFYUI_DIR}/custom_nodes_disabled/${dir_name}_incomplete_$(date +%Y%m%d_%H%M%S)"
    fi
    # Eliminados clones recursivos para que la clonación de Git vaya a toda velocidad
    git clone --depth 1 "$repo_url" "$target_dir"
  fi
}

clone_or_update_safe() {
  run_maybe_nonfatal "clone/update $2" clone_or_update "$1" "$2"
}

install_node_requirements() {
  if [ -f "${1}/requirements.txt" ]; then
    fast_pip -r "${1}/requirements.txt"
  fi
}

run_node_install_script() {
  if [ -f "${1}/install.py" ]; then
    python "${1}/install.py"
  elif [ -f "${1}/install.sh" ]; then
    bash "${1}/install.sh"
  fi
}

install_seedvr2_requirements() {
  local requirements_file="${SEEDVR2_DIR}/requirements.txt"
  local filtered_requirements="${WORKSPACE_DIR}/.seedvr2_requirements_without_torch.txt"

  mkdir -p "$WORKSPACE_DIR"
  if [ ! -f "$requirements_file" ]; then
    log "ERROR: no existe $requirements_file"
    return 1
  fi

  # No reinstalar torch/torchvision: la imagen de Vast ya incluye un par CUDA compatible.
  # Reinstalarlos desde un requirements.txt sin índice CUDA suele provocar el Import Failed.
  awk '
    BEGIN { IGNORECASE=1 }
    !/^[[:space:]]*torch([[:space:]]|$|[<>=!~])/ &&
    !/^[[:space:]]*torchvision([[:space:]]|$|[<>=!~])/
  ' "$requirements_file" > "$filtered_requirements"

  fast_pip -r "$filtered_requirements"
  rm -f "$filtered_requirements"
  sanitize_broken_torchao
}

sanitize_broken_torchao() {
  local test_log="${WORKSPACE_DIR}/seedvr2_diffusers_import.log"

  if python - <<'PY_CHECK' >"$test_log" 2>&1
from diffusers.models.autoencoders.vae import DecoderOutput, DiagonalGaussianDistribution
print("diffusers import OK")
PY_CHECK
  then
    rm -f "$test_log"
    return 0
  fi

  if grep -qi "torchao" "$test_log" && python -m pip show torchao >/dev/null 2>&1; then
    log "Detectado torchao incompatible con diffusers; se elimina porque SeedVR2 no lo necesita."
    fast_pip_uninstall torchao
    if python - <<'PY_CHECK' >>"$test_log" 2>&1
from diffusers.models.autoencoders.vae import DecoderOutput, DiagonalGaussianDistribution
print("diffusers import OK after removing torchao")
PY_CHECK
    then
      rm -f "$test_log"
      return 0
    fi
  fi

  log "ERROR al importar diffusers para SeedVR2:"
  cat "$test_log"
  return 1
}

validate_seedvr2_import() {
  if [ "$INSTALL_SEEDVR2" != "1" ]; then
    return 0
  fi

  log "Validando imports de torch, torchvision y SeedVR2..."
  (
    cd "$COMFYUI_DIR"
    PYTHONPATH="${COMFYUI_DIR}:${PYTHONPATH:-}" python - "$SEEDVR2_DIR" <<'PY_VALIDATE'
import importlib.util
import pathlib
import sys

import torch
import torchvision

node_dir = pathlib.Path(sys.argv[1]).resolve()
init_file = node_dir / "__init__.py"
if not init_file.is_file():
    raise FileNotFoundError(init_file)

package_name = "seedvr2_videoupscaler"
spec = importlib.util.spec_from_file_location(
    package_name,
    init_file,
    submodule_search_locations=[str(node_dir)],
)
if spec is None or spec.loader is None:
    raise RuntimeError("No se pudo crear el import spec de SeedVR2")
module = importlib.util.module_from_spec(spec)
sys.modules[package_name] = module
spec.loader.exec_module(module)
print(f"torch={torch.__version__}, torchvision={torchvision.__version__}, SeedVR2 import OK")
PY_VALIDATE
  )
}

disable_custom_node_if_present() {
  local src_dir="${CUSTOM_NODES_DIR}/${1}"
  if [ -d "$src_dir" ]; then
    mkdir -p "${COMFYUI_DIR}/custom_nodes_disabled"
    mv "$src_dir" "${COMFYUI_DIR}/custom_nodes_disabled/${1}_$(date +%Y%m%d_%H%M%S)"
  fi
}

dedupe_comfyui_manager() {
  if [ -d "${CUSTOM_NODES_DIR}/ComfyUI-Manager" ] && [ -d "${CUSTOM_NODES_DIR}/comfyui-manager" ]; then
    disable_custom_node_if_present "comfyui-manager"
  fi
}

dedupe_seedvr2() {
  local candidate
  for candidate in "ComfyUI-SeedVR2_VideoUpscaler" "comfyui-seedvr2-videoupscaler"; do
    if [ "$candidate" != "$SEEDVR2_DIR_NAME" ] && [ -d "${CUSTOM_NODES_DIR}/${candidate}" ]; then
      log "Desactivando instalación duplicada/antigua de SeedVR2: ${candidate}"
      disable_custom_node_if_present "$candidate"
    fi
  done
}

install_custom_nodes() {
  log "Clonando nodos personalizados necesarios..."
  dedupe_comfyui_manager
  dedupe_seedvr2
  if [ "$INSTALL_COMFYUI_MANAGER" = "1" ]; then
    clone_or_update_safe "https://github.com/Comfy-Org/ComfyUI-Manager.git" "ComfyUI-Manager"
    dedupe_comfyui_manager
  fi

  clone_or_update_safe "https://github.com/AcademiaSD/comfyui_AcademiaSD.git" "comfyui_AcademiaSD"
  clone_or_update_safe "https://github.com/city96/ComfyUI-GGUF.git" "ComfyUI-GGUF"
  clone_or_update_safe "https://github.com/yolain/ComfyUI-Easy-Use.git" "ComfyUI-Easy-Use"
  clone_or_update_safe "https://github.com/yanokusnir-ai/one-node-flux-2-klein.git" "one-node-flux-2-klein"
  clone_or_update_safe "https://github.com/lquesada/ComfyUI-Inpaint-CropAndStitch.git" "ComfyUI-Inpaint-CropAndStitch"

  if [ "$INSTALL_SEEDVR2" = "1" ]; then
    log "Instalando SeedVR2 desde el repositorio oficial actual..."
    clone_or_update "$SEEDVR2_REPO_URL" "$SEEDVR2_DIR_NAME"
  else
    log "INSTALL_SEEDVR2=0: se omite SeedVR2 sin desactivar instalaciones existentes."
  fi

  local node_dirs=(
    "${CUSTOM_NODES_DIR}/ComfyUI-Manager"
    "${CUSTOM_NODES_DIR}/comfyui_AcademiaSD"
    "${CUSTOM_NODES_DIR}/ComfyUI-GGUF"
    "${CUSTOM_NODES_DIR}/ComfyUI-Easy-Use"
    "${CUSTOM_NODES_DIR}/one-node-flux-2-klein"
    "${CUSTOM_NODES_DIR}/ComfyUI-Inpaint-CropAndStitch"
  )
  log "Instalando librerías de los nodos opcionales..."
  for nd in "${node_dirs[@]}"; do
    run_maybe_nonfatal "requirements de $nd" install_node_requirements "$nd"
    run_maybe_nonfatal "instalador de $nd" run_node_install_script "$nd"
  done

  if [ "$INSTALL_SEEDVR2" = "1" ]; then
    log "Instalando dependencias obligatorias de SeedVR2..."
    install_seedvr2_requirements
    run_node_install_script "$SEEDVR2_DIR"
  fi
}

download_workflow() {
  local url="$1"
  local output="$2"
  local temp="${output}.tmp"

  curl -sSfL --retry 5 --retry-all-errors -o "$temp" "$url"
  mv -f "$temp" "$output"
}

download_workflows() {
  mkdir -p "$WORKFLOW_DIR"
  download_workflow "$WORKFLOW_URL_IDEOGRAM4" "$WORKFLOW_FILE_IDEOGRAM4" || true

  if [ "$INSTALL_SEEDVR2" = "1" ]; then
    download_workflow "$WORKFLOW_URL_SEEDVR2" "$WORKFLOW_FILE_SEEDVR2"
  fi
}

add_hf_model() {
  HF_MODELS+=("${1}|${2}|${3}")
}

build_model_list() {
  HF_MODELS=()

  if [ "$INSTALL_SEEDVR2" = "1" ] && [ "$DOWNLOAD_SEEDVR2_MODELS" = "1" ]; then
    add_hf_model "numz/SeedVR2_comfyUI" "seedvr2_ema_3b_fp16.safetensors" "${MODELS_DIR}/SEEDVR2/seedvr2_ema_3b_fp16.safetensors"
    add_hf_model "numz/SeedVR2_comfyUI" "ema_vae_fp16.safetensors" "${MODELS_DIR}/SEEDVR2/ema_vae_fp16.safetensors"
  fi
  
  if [ "$DOWNLOAD_IDEOGRAM4" = "1" ]; then
    add_hf_model "Comfy-Org/Ideogram-4" "diffusion_models/ideogram4_fp8_scaled.safetensors" "${MODELS_DIR}/diffusion_models/ideogram4_fp8_scaled.safetensors"
    if [ "$DOWNLOAD_IDEOGRAM4_UNCONDITIONAL" = "1" ]; then
      add_hf_model "Comfy-Org/Ideogram-4" "diffusion_models/ideogram4_unconditional_fp8_scaled.safetensors" "${MODELS_DIR}/diffusion_models/ideogram4_unconditional_fp8_scaled.safetensors"
    fi
    add_hf_model "Comfy-Org/Ideogram-4" "text_encoders/qwen3vl_8b_fp8_scaled.safetensors" "${MODELS_DIR}/text_encoders/qwen3vl_8b_fp8_scaled.safetensors"
    add_hf_model "HauhauCS/Qwen3VL-8B-Uncensored-HauhauCS-Aggressive" "Qwen3VL-8B-Uncensored-HauhauCS-Aggressive-Q4_K_M.gguf" "${MODELS_DIR}/text_encoders/Qwen3VL-8B-Uncensored-HauhauCS-Aggressive-Q4_K_M.gguf"
    add_hf_model "Comfy-Org/gemma-4" "text_encoders/gemma4_e4b_it_fp8_scaled.safetensors" "${MODELS_DIR}/text_encoders/gemma4_e4b_it_fp8_scaled.safetensors"
    add_hf_model "Comfy-Org/Ideogram-4" "vae/flux2-vae.safetensors" "${MODELS_DIR}/vae/flux2-vae.safetensors"
  fi

  if [ "$DOWNLOAD_IDEOGRAM_NVFP4" = "1" ]; then
    add_hf_model "Comfy-Org/Ideogram-4" "diffusion_models/ideogram4_nvfp4_mixed.safetensors" "${MODELS_DIR}/diffusion_models/ideogram4_nvfp4_mixed.safetensors"
    add_hf_model "Comfy-Org/Ideogram-4" "text_encoders/qwen3vl_8b_nvfp4.safetensors" "${MODELS_DIR}/text_encoders/qwen3vl_8b_nvfp4.safetensors"
  fi

  # REQUERIMIENTOS EXCLUSIVOS FLUX.2 KLEIN 9B FP8
  if [ "$DOWNLOAD_FLUX2_KLEIN_9B_FP8" = "1" ]; then
    add_hf_model "black-forest-labs/FLUX.2-klein-9b-fp8" "flux-2-klein-9b-fp8.safetensors" "${MODELS_DIR}/diffusion_models/flux-2-klein-9b-fp8.safetensors"
    add_hf_model "Comfy-Org/vae-text-encorder-for-flux-klein-9b" "split_files/text_encoders/qwen_3_8b_fp8mixed.safetensors" "${MODELS_DIR}/text_encoders/qwen_3_8b_fp8mixed.safetensors"
    add_hf_model "Comfy-Org/vae-text-encorder-for-flux-klein-9b" "split_files/vae/flux2-vae.safetensors" "${MODELS_DIR}/vae/flux2-vae.safetensors"
  fi

  # REQUERIMIENTOS ADONIS LORAS
  if [ "$DOWNLOAD_ADONIS_FLUX2KLEIN" = "1" ]; then
    add_hf_model "n8te0/adonis_flux2klein" "adonis_base.safetensors" "${MODELS_DIR}/loras/adonis_base.safetensors"
    add_hf_model "n8te0/adonis_flux2klein" "adonis_post.safetensors" "${MODELS_DIR}/loras/adonis_post.safetensors"
    add_hf_model "n8te0/adonis_flux2klein" "adonis_refine.safetensors" "${MODELS_DIR}/loras/adonis_refine.safetensors"
    add_hf_model "n8te0/adonis_flux2klein" "Adonis_Workflow.json" "${WORKFLOW_DIR}/Adonis_Workflow.json"
  fi

  # REQUERIMIENTOS ADICIONALES REQUERIDOS POR EL NODO ONE-NODE (Faceswap, Pose, BiRefNet)
  log "Añadiendo recursos específicos de One-Node Flux.2 Klein..."
  add_hf_model "yanokusnir/flux-2-klein-one-node" "faceswap_flux_klein_v1.safetensors" "${MODELS_DIR}/loras/faceswap_flux_klein_v1.safetensors"
  add_hf_model "yanokusnir/flux-2-klein-one-node" "bfs_head_swap_9b.safetensors" "${MODELS_DIR}/loras/bfs_head_swap_9b.safetensors"
  add_hf_model "yanokusnir/flux-2-klein-one-node" "bfs_head_swap_4b.safetensors" "${MODELS_DIR}/loras/bfs_head_swap_4b.safetensors"
  add_hf_model "yanokusnir/flux-2-klein-one-node" "pose_flux_klein_v1.safetensors" "${MODELS_DIR}/loras/pose_flux_klein_v1.safetensors"
  add_hf_model "yanokusnir/flux-2-klein-one-node" "refcontrol_v2_poses_9b.safetensors" "${MODELS_DIR}/loras/refcontrol_v2_poses_9b.safetensors"
  add_hf_model "Comfy-Org/BiRefNet" "birefnet.safetensors" "${MODELS_DIR}/background_removal/birefnet.safetensors"
}

download_all_hf_models() {
  if [ "${#HF_MODELS[@]}" -eq 0 ]; then return 0; fi
  mkdir -p "$HF_STAGING_DIR"

  if [ -n "$HF_TOKEN" ]; then
    hf auth login --token "$HF_TOKEN" >/dev/null 2>&1 || true
  fi

  log "Descargando ${#HF_MODELS[@]} archivos pesados con paralelismo activo (Máx: ${HF_MAX_PARALLEL})..."

  local pids=()
  local model repo file_path output_path

  for model in "${HF_MODELS[@]}"; do
    repo="${model%%|*}"
    file_path="${model#*|}"
    file_path="${file_path%%|*}"
    output_path="${model##*|}"
    download_hf_file "$repo" "$file_path" "$output_path" &
    pids+=("$!")
  done

  local failed=0
  for pid in "${pids[@]}"; do
    if ! wait "$pid"; then failed=1; fi
  done

  if [ "$failed" -ne 0 ]; then return 1; fi
}

download_hf_file() {
  local repo="$1"
  local file_path="$2"
  local output_path="$3"
  local lockfile="${output_path}.lock"
  local slot
  local temp_dir

  slot=$(acquire_slot)
  mkdir -p "$(dirname "$output_path")"

  while ! mkdir "$lockfile" 2>/dev/null; do
    sleep 1
  done

  if [ -s "$output_path" ]; then
    rmdir "$lockfile" || true
    release_slot "$slot"
    return 0
  fi

  temp_dir=$(mktemp -d "${HF_STAGING_DIR}/download.XXXXXX")
  local hf_token_args=()
  if [ -n "$HF_TOKEN" ]; then hf_token_args=(--token "$HF_TOKEN"); fi

  log "Descargando vía hf_transfer: ${repo}/${file_path}"
  if hf download "$repo" "$file_path" --local-dir "$temp_dir" "${hf_token_args[@]}" >/dev/null 2>&1; then
    if [ -f "${temp_dir}/${file_path}" ]; then
      mv -f "${temp_dir}/${file_path}" "$output_path"
      rm -rf "$temp_dir"
      rmdir "$lockfile" || true
      release_slot "$slot"
      return 0
    fi
  fi

  rm -rf "$temp_dir"
  rmdir "$lockfile" || true
  release_slot "$slot"
  return 1
}

acquire_slot() {
  local i slot
  while true; do
    i=1
    while [ "$i" -le "$HF_MAX_PARALLEL" ]; do
      slot="${HF_SEMAPHORE_DIR}/slot_${i}"
      if mkdir "$slot" 2>/dev/null; then
        echo "$slot"
        return 0
      fi
      i=$((i + 1))
    done
    sleep 0.2
  done
}

release_slot() {
  rmdir "$1" 2>/dev/null || rm -rf "$1"
}

write_comfyui_memory_launchers() {
  cat > "${WORKSPACE_DIR}/start_comfyui_light_ram.sh" <<EOF_LAUNCHER
#!/bin/bash
cd "${COMFYUI_DIR}"
if [ -f /venv/main/bin/activate ]; then
  . /venv/main/bin/activate
elif [ -f "${COMFYUI_DIR}/venv/bin/activate" ]; then
  . "${COMFYUI_DIR}/venv/bin/activate"
fi
exec python main.py --listen 0.0.0.0 --port "\${PORT:-8188}" ${COMFYUI_MEMORY_ARGS} "\$@"
EOF_LAUNCHER
  chmod +x "${WORKSPACE_DIR}/start_comfyui_light_ram.sh"
}

main "$@"
