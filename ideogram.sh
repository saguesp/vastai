#!/bin/bash
# =============================================================================
# Provisioning vast.ai - One Node · Ideogram 4.6 Edit Studio (ComfyUI)
# Instala SOLO lo necesario para el nodo OneNodeI46Edit, con los modelos de mayor calidad:
#   - Transformer Ideogram 4.6 en bf16 (18.6 GB, sin cuantizar)
#   - Text encoder Qwen3-VL 8B fp8_scaled (10.6 GB, la mejor version en formato ComfyUI)
#   - VAE flux2-vae
#   - (opcional) LoRA de Magic Prompt de edicion  -> necesita HF_TOKEN + licencia aceptada
#   - (opcional) 4x-UltraSharp (67 MB) para el reescalado final con modelo del panel
#   - el custom node (zip de tu repo de GitHub)
# Uso en vast.ai: variable de entorno PROVISIONING_SCRIPT=<URL raw de este archivo>
#
# Variables opcionales (Environment variables de la plantilla de vast.ai):
#   HF_TOKEN            token de Hugging Face (necesario para el LoRA de Magic Prompt y el bf16 oficial)
#   GITHUB_TOKEN        solo si tu repo con el zip es privado
#   ONENODE_ZIP_URL     URL raw del zip del nodo (por defecto tu repo saguesp/vastai)
#   COMFYUI_DIR         ruta de ComfyUI (por defecto $WORKSPACE/ComfyUI)
#   COMFY_UPDATE        auto (defecto: solo si la version es < 0.48) | 1 (siempre) | 0 (nunca)
#   USE_OFFICIAL_BF16   1 = bajar el bf16 oficial (repo gated de ideogram-ai) en vez del de AcademiaSD
#   INSTALL_UPSCALER    1 (defecto) = bajar 4x-UltraSharp a models/upscale_models | 0 = no
#   DRY_RUN             1 = solo muestra lo que haria
# La licencia de los pesos de Ideogram 4.6 es de USO NO COMERCIAL.
# =============================================================================

set -u

# --- entorno --------------------------------------------------------------
if [ -f /venv/main/bin/activate ]; then
    # shellcheck disable=SC1091
    source /venv/main/bin/activate
fi
WORKSPACE="${WORKSPACE:-/workspace}"
COMFYUI_DIR="${COMFYUI_DIR:-${WORKSPACE}/ComfyUI}"
ONENODE_ZIP_URL="${ONENODE_ZIP_URL:-https://raw.githubusercontent.com/saguesp/vastai/main/ComfyUI-OneNode-Ideogram46Edit.zip}"
COMFY_UPDATE="${COMFY_UPDATE:-auto}"
USE_OFFICIAL_BF16="${USE_OFFICIAL_BF16:-0}"
DRY_RUN="${DRY_RUN:-0}"
INSTALL_UPSCALER="${INSTALL_UPSCALER:-1}"
MIN_COMFY_VERSION="0.48.0"

HF_BASE_ACADEMIA="https://huggingface.co/AcademiaSD/Ideogram4.6_weights/resolve/main"
HF_COMFYORG="https://huggingface.co/Comfy-Org/Ideogram-4/resolve/main"
HF_OFFICIAL="https://huggingface.co/ideogram-ai/Ideogram-4.6-dev-Comfy/resolve/main"

ERRORS=0
log()  { printf '\033[1;36m[Ideogram46]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[Ideogram46] AVISO:\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[Ideogram46] ERROR:\033[0m %s\n' "$*"; ERRORS=$((ERRORS+1)); }

# --- utilidades -----------------------------------------------------------
# version_ge A B  -> 0 si A >= B (formato X.Y.Z)
version_ge() {
    [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$2" ]
}

comfy_version() {
    local f="${COMFYUI_DIR}/comfyui_version.py"
    [ -f "$f" ] && sed -n 's/^__version__ *= *"\([0-9.]*\)".*/\1/p' "$f" | head -n1
}

file_size() { stat -c %s "$1" 2>/dev/null || echo 0; }

# dl "<url1> [url2 ...]" <carpeta destino> <nombre> <tamano minimo en bytes> [auth_hf]
#   - reanuda descargas, reintenta, prueba URLs alternativas y valida el tamano minimo
dl() {
    local urls="$1" dir="$2" name="$3" minsize="$4" auth="${5:-0}"
    local dest="${dir}/${name}"
    mkdir -p "$dir"
    if [ "$(file_size "$dest")" -ge "$minsize" ]; then
        log "Ya existe: ${name} ($(( $(file_size "$dest") / 1048576 )) MB), se omite."
        return 0
    fi
    if [ "$DRY_RUN" = "1" ]; then log "[dry-run] descargaria ${name} desde: ${urls}"; return 0; fi
    local url hdr=()
    for url in $urls; do
        hdr=()
        if [ "$auth" = "1" ] && [ -n "${HF_TOKEN:-}" ]; then hdr=(-H "Authorization: Bearer ${HF_TOKEN}"); fi
        log "Descargando ${name} <- ${url}"
        local try
        for try in 1 2 3; do
            if command -v aria2c >/dev/null 2>&1; then
                local a2hdr=()
                if [ ${#hdr[@]} -gt 0 ]; then a2hdr=(--header="Authorization: Bearer ${HF_TOKEN}"); fi
                aria2c -x 8 -s 8 -k 8M -c --console-log-level=warn --summary-interval=0 \
                       ${a2hdr[@]+"${a2hdr[@]}"} -d "$dir" -o "$name" "$url"
            else
                curl -L --fail -sS --retry 3 --retry-delay 5 -C - ${hdr[@]+"${hdr[@]}"} -o "$dest" "$url"
                # curl 33 = el servidor no admite reanudar: se descarta el parcial y se reintenta desde cero
                if [ $? -eq 33 ]; then rm -f "$dest"; fi
            fi
            if [ "$(file_size "$dest")" -ge "$minsize" ]; then
                log "OK: ${name} ($(( $(file_size "$dest") / 1048576 )) MB)"
                return 0
            fi
            warn "Intento ${try}/3 incompleto para ${name}."
            sleep 3
        done
        warn "Fallo con ${url}"
    done
    err "No se pudo descargar ${name}. Si es un repo restringido, comprueba HF_TOKEN y que aceptaste la licencia en Hugging Face. (Lo ya descargado se conserva y se reanuda al relanzar.)"
    return 1
}

# --- 0) comprobaciones ----------------------------------------------------
log "Provisioning Ideogram 4.6 Edit | ComfyUI en: ${COMFYUI_DIR}"
if [ ! -d "$COMFYUI_DIR" ]; then
    err "No existe ${COMFYUI_DIR}. Define COMFYUI_DIR con la ruta correcta de ComfyUI."
    exit 1
fi
FREE_GB=$(df -BG --output=avail "$COMFYUI_DIR" 2>/dev/null | tail -n1 | tr -dc '0-9')
if [ -n "${FREE_GB:-}" ] && [ "$FREE_GB" -lt 45 ]; then
    warn "Solo hay ${FREE_GB} GB libres y los modelos ocupan ~31 GB mas el sistema. Recomendado: 80 GB de disco o mas."
fi

# --- 1) ComfyUI >= 0.48 (soporte nativo de Ideogram 4.6) ----------------------
CUR_VER="$(comfy_version)"
log "Version de ComfyUI: ${CUR_VER:-desconocida}"
NEED_UPDATE=0
case "$COMFY_UPDATE" in
    1) NEED_UPDATE=1 ;;
    0) NEED_UPDATE=0 ;;
    *) if [ -z "$CUR_VER" ] || ! version_ge "$CUR_VER" "$MIN_COMFY_VERSION"; then NEED_UPDATE=1; fi ;;
esac
if [ "$NEED_UPDATE" = "1" ]; then
    if [ "$DRY_RUN" = "1" ]; then
        log "[dry-run] actualizaria ComfyUI (git pull + requirements)"
    elif [ -d "${COMFYUI_DIR}/.git" ]; then
        log "Actualizando ComfyUI (git pull)..."
        ( cd "$COMFYUI_DIR" \
          && git fetch --quiet origin \
          && git checkout --quiet "$(git symbolic-ref --short -q HEAD || echo master)" \
          && git pull --ff-only --quiet ) \
          || warn "git pull no pudo completarse (cambios locales?). Revisa ComfyUI manualmente."
        if [ -f "${COMFYUI_DIR}/requirements.txt" ]; then
            pip install -q -r "${COMFYUI_DIR}/requirements.txt" || warn "pip install de requirements fallo."
        fi
        CUR_VER="$(comfy_version)"
        log "ComfyUI ahora: ${CUR_VER:-desconocida}"
    else
        warn "${COMFYUI_DIR} no es un repositorio git: no puedo actualizarlo solo."
    fi
fi
if [ "$DRY_RUN" != "1" ] && { [ -z "$CUR_VER" ] || ! version_ge "$CUR_VER" "$MIN_COMFY_VERSION"; }; then
    err "ComfyUI ${CUR_VER:-?} es anterior a ${MIN_COMFY_VERSION}: no trae Ideogram 4.6 nativo. El nodo no funcionara hasta actualizar."
fi

# --- 2) Custom node: One Node Ideogram 4.6 Edit ---------------------------------
NODE_DIR="${COMFYUI_DIR}/custom_nodes/ComfyUI-OneNode-Ideogram46Edit"
if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] instalaria el nodo desde ${ONENODE_ZIP_URL}"
else
    TMPZ="$(mktemp -d)"
    AUTHH=()
    if [ -n "${GITHUB_TOKEN:-}" ]; then AUTHH=(-H "Authorization: token ${GITHUB_TOKEN}"); fi
    log "Descargando el nodo: ${ONENODE_ZIP_URL}"
    if curl -L --fail -sS --retry 3 ${AUTHH[@]+"${AUTHH[@]}"} -o "${TMPZ}/node.zip" "$ONENODE_ZIP_URL"; then
        rm -rf "$NODE_DIR"
        if command -v unzip >/dev/null 2>&1; then
            unzip -q -o "${TMPZ}/node.zip" -d "${COMFYUI_DIR}/custom_nodes/" || err "unzip fallo"
        else
            python3 -c "import zipfile,sys; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "${TMPZ}/node.zip" "${COMFYUI_DIR}/custom_nodes/" || err "extraccion del zip fallo"
        fi
        if [ -f "${NODE_DIR}/__init__.py" ]; then log "Nodo instalado en ${NODE_DIR}"; else err "El zip no contiene la carpeta ComfyUI-OneNode-Ideogram46Edit/__init__.py"; fi
    else
        err "No se pudo bajar el zip del nodo. Sube ComfyUI-OneNode-Ideogram46Edit.zip a tu repo o define ONENODE_ZIP_URL (y GITHUB_TOKEN si es privado)."
    fi
    rm -rf "$TMPZ"
fi

# --- 3) Modelos ------------------------------------------------------------
MODELS="${COMFYUI_DIR}/models"
(
    # Transformer: bf16 (maxima calidad). AcademiaSD es publico; el oficial es gated.
    if [ "$USE_OFFICIAL_BF16" = "1" ] && [ -n "${HF_TOKEN:-}" ]; then
        dl "${HF_OFFICIAL}/diffusion_models/ideogram_4.6_bf16.safetensors" \
           "${MODELS}/diffusion_models" "ideogram_4.6_bf16.safetensors" 18000000000 1
    else
        dl "${HF_BASE_ACADEMIA}/Ideogram-4.6-dev_transformer_bf16.safetensors" \
           "${MODELS}/diffusion_models" "Ideogram-4.6-dev_transformer_bf16.safetensors" 18000000000 1
    fi
) &
(
    dl "${HF_COMFYORG}/text_encoders/qwen3vl_8b_fp8_scaled.safetensors" \
       "${MODELS}/text_encoders" "qwen3vl_8b_fp8_scaled.safetensors" 10000000000 1
) &
(
    dl "${HF_COMFYORG}/vae/flux2-vae.safetensors https://huggingface.co/Comfy-Org/flux2-dev/resolve/main/split_files/vae/flux2-vae.safetensors" \
       "${MODELS}/vae" "flux2-vae.safetensors" 300000000 1
    # VAE original de 4.6 (alternativa por si prefieres compararlo en el nodo)
    dl "${HF_BASE_ACADEMIA}/vae/ideogram46-vae.safetensors" \
       "${MODELS}/vae" "ideogram46-vae.safetensors" 300000000 1
) &
wait

# Los errores dentro de subshells no se propagan: se comprueban los archivos imprescindibles aqui.
if [ "$DRY_RUN" != "1" ]; then
    BF16_FILE="Ideogram-4.6-dev_transformer_bf16.safetensors"
    if [ "$USE_OFFICIAL_BF16" = "1" ] && [ -n "${HF_TOKEN:-}" ]; then BF16_FILE="ideogram_4.6_bf16.safetensors"; fi
    [ "$(file_size "${MODELS}/diffusion_models/${BF16_FILE}")" -ge 18000000000 ] || err "Falta el transformer bf16 (${BF16_FILE})."
    [ "$(file_size "${MODELS}/text_encoders/qwen3vl_8b_fp8_scaled.safetensors")" -ge 10000000000 ] || err "Falta el text encoder qwen3vl_8b_fp8_scaled."
    [ "$(file_size "${MODELS}/vae/flux2-vae.safetensors")" -ge 300000000 ] || err "Falta el VAE flux2-vae."
fi

# LoRA de Magic Prompt (gated): solo si hay token. Es opcional: si falla no se cuenta como error.
if [ -n "${HF_TOKEN:-}" ]; then
    ERRORS_BEFORE_LORA=$ERRORS
    dl "${HF_OFFICIAL}/loras/qwen3vl_8b_ideogram_4.6_magic_prompt_lora_bf16.safetensors" \
       "${MODELS}/loras" "qwen3vl_8b_ideogram_4.6_magic_prompt_lora_bf16.safetensors" 1000000 1 \
       || { ERRORS=$ERRORS_BEFORE_LORA; warn "No se pudo bajar el LoRA de Magic Prompt (opcional). Acepta la licencia en https://huggingface.co/ideogram-ai/Ideogram-4.6-dev-Comfy y revisa HF_TOKEN."; }
else
    warn "Sin HF_TOKEN: no se descarga el LoRA de Magic Prompt (mejora mucho las ediciones con instrucciones cortas)."
    warn "Para activarlo: acepta la licencia en Hugging Face (ideogram-ai/Ideogram-4.6-dev-Comfy), crea un token y define HF_TOKEN."
fi

# Reescalador final con modelo (opcional, 67 MB). Si falla no se cuenta como error: el panel usa bicubico.
if [ "$INSTALL_UPSCALER" = "1" ]; then
    ERRORS_BEFORE_UP=$ERRORS
    dl "https://huggingface.co/Kim2091/UltraSharp/resolve/main/4x-UltraSharp.safetensors" \
       "${MODELS}/upscale_models" "4x-UltraSharp.safetensors" 60000000 0 \
       || { ERRORS=$ERRORS_BEFORE_UP; warn "No se pudo bajar 4x-UltraSharp (opcional): el reescalado final usara bicubico."; }
fi

# --- 4) Resumen -------------------------------------------------------------
log "------------------------- RESUMEN -------------------------"
for f in "diffusion_models/Ideogram-4.6-dev_transformer_bf16.safetensors" \
         "diffusion_models/ideogram_4.6_bf16.safetensors" \
         "text_encoders/qwen3vl_8b_fp8_scaled.safetensors" \
         "vae/flux2-vae.safetensors" \
         "vae/ideogram46-vae.safetensors" \
         "loras/qwen3vl_8b_ideogram_4.6_magic_prompt_lora_bf16.safetensors" \
         "upscale_models/4x-UltraSharp.safetensors"; do
    if [ -f "${MODELS}/${f}" ]; then log "  [OK]    ${f} ($(( $(file_size "${MODELS}/${f}") / 1048576 )) MB)"; else log "  [falta] ${f}"; fi
done
[ -f "${NODE_DIR}/__init__.py" ] && log "  [OK]    custom node OneNode Ideogram46Edit" || log "  [falta] custom node OneNode Ideogram46Edit"
if [ "$ERRORS" -gt 0 ]; then
    err "Provisioning terminado con ${ERRORS} error(es). Revisa los mensajes anteriores."
    exit 1
fi
log "Listo. Si ComfyUI ya estaba arrancado, reinicialo para cargar el nodo y los modelos."
exit 0
