#!/bin/bash
# Modulo 5: Benchmark de Inferencia (vLLM Llama-3.3-70B) - v12 (verificacao de dependencias: Docker, runtime NVIDIA, espaco em disco, Docker Hub e Hugging Face + modo --dependencias + pipefail + deteccao de falha + imagem vLLM fixa + dataset explicito + permissoes do cache HF + modelo configuravel)

# Uso: ./05_vllm_benchmark.sh                  executa o benchmark (token em HF_TOKEN ou digitado)
#      ./05_vllm_benchmark.sh --dependencias    apenas verifica (e corrige, se possivel) as dependencias; codigo 0 = prontas
# Codigos de saida: 0 = concluido | 1 = falha ou dependencia faltando

set -eo pipefail

BASE_DIR="$HOME/homologacao"
mkdir -p "$BASE_DIR/benchmark"
mkdir -p "$BASE_DIR/logs"
# Biblioteca de verificacao de dependencias (fica no mesmo diretorio dos modulos)
DEP_LIB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)/lib_dependencias.sh"
if [ ! -f "$DEP_LIB" ]; then
    echo "ERRO: $DEP_LIB nao encontrado. Baixe o pacote completo do GPU-Homolog (todos os arquivos no mesmo diretorio)."
    exit 1
fi
# shellcheck source=lib_dependencias.sh
. "$DEP_LIB"

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
FULL_LOG="$BASE_DIR/logs/vllm_full_${TIMESTAMP}.log"
SUMMARY_LOG="$BASE_DIR/benchmark/vllm_resumo_${TIMESTAMP}.txt"

# Versao fixa da imagem do vLLM (garante resultados comparaveis entre homologacoes)
VLLM_IMAGE="vllm/vllm-openai:v0.34.0"
# Modelo do benchmark (restrito no Hugging Face: a conta do token precisa ter acesso aprovado)
VLLM_MODEL="meta-llama/Llama-3.3-70B-Instruct"
# Espaco livre minimo (GB): cache do Hugging Face (o modelo de 70B em BF16 ocupa ~140 GB) e Docker (imagem do vLLM).
# O que ja estiver baixado e descontado. Configuravel por variavel de ambiente.
VLLM_MIN_HF_GB="${VLLM_MIN_HF_GB:-200}"
VLLM_MIN_DOCKER_GB="${VLLM_MIN_DOCKER_GB:-30}"
DATASET="$BASE_DIR/benchmark/ShareGPT_V3_unfiltered_cleaned_split.json"
HF_CACHE="$HOME/.cache/huggingface"

log() { echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1" | tee -a "$FULL_LOG"; }

# ==============================================================================
# Dependencias: Docker + runtime NVIDIA, espaco em disco, acesso ao Docker Hub e ao Hugging Face
# ==============================================================================
check_deps() {
    local ok=0 model_gb root free
    if dep_cmd "Docker" docker -; then
        dep_service "Docker" docker || ok=1
        if sudo docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q '"nvidia"'; then
            dep_record "Docker" "runtime nvidia registrado" "registrado" "registrado" OK
        else
            dep_record "Docker" "runtime nvidia registrado" "registrado" "ausente (execute o Modulo 1)" FALTANDO; ok=1
        fi
    else
        ok=1
    fi
    # Cache do Hugging Face: desconta o que do modelo ja estiver baixado
    model_gb=$(du -sBG "$HF_CACHE/hub/models--${VLLM_MODEL//\//--}" 2>/dev/null | cut -f1 | tr -dc '0-9' || true)
    dep_disk "vLLM" "cache do Hugging Face (modelo)" "$HF_CACHE" "$(( VLLM_MIN_HF_GB - ${model_gb:-0} > 0 ? VLLM_MIN_HF_GB - ${model_gb:-0} : 0 ))" || ok=1
    # Imagem do vLLM: se ja estiver no Docker, nao precisa de espaco nem do Docker Hub
    if [ "$ok" -eq 0 ] && sudo docker image inspect "$VLLM_IMAGE" &>/dev/null; then
        dep_record "vLLM" "imagem $VLLM_IMAGE" "presente ou baixavel" "presente localmente" OK
    else
        root=$(sudo docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)
        dep_disk "vLLM" "Docker (imagem do vLLM)" "${root:-/var/lib/docker}" "$VLLM_MIN_DOCKER_GB" || ok=1
        dep_url "vLLM" "Docker Hub (imagem $VLLM_IMAGE)" "https://registry-1.docker.io/v2/" || true
    fi
    if [ ! -s "$DATASET" ]; then
        dep_url "vLLM" "Hugging Face (dataset ShareGPT)" "https://huggingface.co" || true
    else
        dep_record "vLLM" "dataset ShareGPT" "presente ou baixavel" "presente localmente" OK
    fi
    return "$ok"
}
if ! check_deps; then
    log "ERRO: DEPENDENCIA FALTANDO: $(dep_faltando "Docker|vLLM")"
    exit 1
fi
if [ "${1:-}" = "--dependencias" ]; then
    log "Dependencias do benchmark vLLM prontas."
    exit 0
fi

echo "Iniciando Teste de Inferencia vLLM (Llama 3.3 70B)..." | tee -a "$FULL_LOG"
echo "Data: $(date)" | tee -a "$FULL_LOG"

if [ -z "$HF_TOKEN" ]; then
    read -p "Insira o seu Hugging Face Access Token: " HF_TOKEN
fi

if [ ! -s "$DATASET" ]; then
    echo "Baixando dataset no diretorio de benchmark..." | tee -a "$FULL_LOG"
    if ! wget -q --show-progress -O "$DATASET" https://huggingface.co/datasets/anon8231489123/ShareGPT_Vicuna_unfiltered/resolve/main/ShareGPT_V3_unfiltered_cleaned_split.json; then
        rm -f "$DATASET"
        dep_record "vLLM" "dataset ShareGPT" "presente ou baixavel" "download falhou (Hugging Face)" FALTANDO
        log "ERRO: DEPENDENCIA FALTANDO: nao foi possivel baixar o dataset ShareGPT do Hugging Face."
        exit 1
    fi
    dep_record "vLLM" "dataset ShareGPT" "presente ou baixavel" "baixado" OK
fi

# Cache do Hugging Face: criado pelo usuario antes do container (senao o Docker o cria como root)
# e devolvido ao usuario ao final, mesmo em caso de falha
mkdir -p "$HF_CACHE"
trap 'sudo chown -R "$(id -u):$(id -g)" "$HF_CACHE" 2>/dev/null || true' EXIT

echo "Executando o container oficial do vLLM com acesso a todas as GPUs..." | tee -a "$FULL_LOG"

# Fix: O espaco falso (NBSP) e a quebra de linha mal formatada foram corrigidos no comando docker run.
if sudo docker run --rm --gpus all --ipc=host     --entrypoint /bin/bash     -v "$HF_CACHE":/root/.cache/huggingface     -v "$BASE_DIR/benchmark":/workspace     -w /workspace     -e HF_TOKEN="$HF_TOKEN"     -e NCCL_P2P_DISABLE=1     "$VLLM_IMAGE"     -c "vllm bench throughput --backend vllm --model $VLLM_MODEL --tensor-parallel-size 8 --dataset-name sharegpt --dataset-path ShareGPT_V3_unfiltered_cleaned_split.json --num-prompts 1000" 2>&1 | tee -a "$FULL_LOG"; then
    echo "Benchmark de Inferencia concluido!" | tee -a "$FULL_LOG"
else
    echo "ERRO: O benchmark vLLM falhou. Verifique o log completo: $FULL_LOG" | tee -a "$FULL_LOG"
    exit 1
fi

echo "==================================================" > "$SUMMARY_LOG"
echo "RESUMO DO BENCHMARK DE INFERENCIA (vLLM)" >> "$SUMMARY_LOG"
echo "Modelo: $VLLM_MODEL (TP=8)" >> "$SUMMARY_LOG"
echo "Imagem: $VLLM_IMAGE | Digest: $(sudo docker image inspect --format '{{index .RepoDigests 0}}' "$VLLM_IMAGE" 2>/dev/null || echo desconhecido)" >> "$SUMMARY_LOG"
echo "Data da execucao: $(date)" >> "$SUMMARY_LOG"
echo "Host: $(hostname)" >> "$SUMMARY_LOG"
echo "==================================================" >> "$SUMMARY_LOG"

if grep -iq "Throughput" "$FULL_LOG"; then
    grep -i "Throughput" "$FULL_LOG" >> "$SUMMARY_LOG"
else
    echo "Metrica de Throughput nao encontrada de forma explicita no log completo." >> "$SUMMARY_LOG"
fi

echo "==================================================" >> "$SUMMARY_LOG"
echo "Log completo salvo em: $FULL_LOG" >> "$SUMMARY_LOG"

echo ""
cat "$SUMMARY_LOG"
