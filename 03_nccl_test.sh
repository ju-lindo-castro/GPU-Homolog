#!/bin/bash
# Modulo 3: Teste de Comunicacao NCCL (AllReduce) - Versao Universal (v15 - rodada com NVLink oficial em servidores com NVSwitch (falha = INCONCLUSIVO) + verificacao de dependencias (lib_dependencias.sh) e modo --dependencias + criterio de aprovacao + CUDA/NCCL do Modulo 1 + rodadas com e sem P2P + arquitetura detectada)

# Uso: ./03_nccl_test.sh                  executa o teste
#      ./03_nccl_test.sh --dependencias    apenas verifica (e corrige, se possivel) as dependencias; codigo 0 = prontas
# Codigos de saida: 0 = aprovado | 1 = erro de execucao ou dependencia faltando | 3 = reprovado
# Em servidores com NVSwitch (perfil com NVLink "nvswitch"), a rodada com P2P passa pelo NVLink e e a rodada
# oficial do NVLink: se falhar, o resumo traz a linha "NVLINK FALHOU: <motivo>" e o orquestrador marca a etapa
# como INCONCLUSIVO (nao reprova). A rodada sem P2P continua sendo o criterio de aprovacao.

set -eo pipefail

BASE_DIR="$HOME/homologacao"
# Biblioteca de verificacao de dependencias (fica no mesmo diretorio dos modulos)
DEP_LIB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)/lib_dependencias.sh"
if [ ! -f "$DEP_LIB" ]; then
    echo "ERRO: $DEP_LIB nao encontrado. Baixe o pacote completo do GPU-Homolog (todos os arquivos no mesmo diretorio)."
    exit 1
fi
# shellcheck source=lib_dependencias.sh
. "$DEP_LIB"

ensure_dir() {
    local dir_path="$1"
    if [ ! -d "$dir_path" ]; then
        mkdir -p "$dir_path" || exit 1
    fi
}

ensure_dir "$BASE_DIR/benchmark"
ensure_dir "$BASE_DIR/logs"

LOG_FILE="$BASE_DIR/logs/03_nccl_log_de_execucao.txt"
> "$LOG_FILE"

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

log "--- Iniciando Script de Teste NCCL (Modo Universal v15) ---"

# ==============================================================================
# Dependencias: CUDA Toolkit e NCCL (instalados pelo Modulo 1, versoes alinhadas ao driver),
# ferramentas de compilacao do nccl-tests (instaladas aqui se faltarem) e o codigo do nccl-tests
# ==============================================================================
CUDA_HOME=/usr/local/cuda
check_deps() {
    local ok=0
    if [ -x "$CUDA_HOME/bin/nvcc" ]; then
        dep_record "CUDA Toolkit" "nvcc" "instalado em $CUDA_HOME" "$("$CUDA_HOME/bin/nvcc" --version 2>/dev/null | grep -oE 'release [0-9.]+' || true)" OK
    else
        dep_record "CUDA Toolkit" "nvcc" "instalado em $CUDA_HOME" "ausente (execute o Modulo 1)" FALTANDO; ok=1
    fi
    dep_pkg "NCCL" libnccl2 nao-instalar || ok=1
    dep_pkg "NCCL" libnccl-dev nao-instalar || ok=1
    dep_cmd "nccl-tests" git git || ok=1
    dep_cmd "nccl-tests" make make || ok=1
    dep_cmd "nccl-tests" g++ g++ || ok=1
    if [ -d "$BASE_DIR/benchmark/nccl-tests/.git" ]; then
        dep_record "nccl-tests" "codigo-fonte" "copia local ou acesso ao GitHub" "copia local em $BASE_DIR/benchmark/nccl-tests" OK
    elif dep_url "nccl-tests" "GitHub (github.com/NVIDIA/nccl-tests)" "https://github.com/NVIDIA/nccl-tests"; then
        :
    else
        dep_record "nccl-tests" "codigo-fonte" "copia local ou acesso ao GitHub" "sem copia local e sem acesso ao GitHub" FALTANDO; ok=1
    fi
    return "$ok"
}
if ! check_deps; then
    log "ERRO: DEPENDENCIA FALTANDO: $(dep_faltando "CUDA Toolkit|NCCL|nccl-tests")"
    exit 1
fi
if [ "${1:-}" = "--dependencias" ]; then
    log "Dependencias do teste NCCL prontas."
    exit 0
fi
log "CUDA: $("$CUDA_HOME/bin/nvcc" --version | grep -oE 'release [0-9.]+' || true) | NCCL: $(dpkg-query -W -f='${Version}' libnccl2 2>/dev/null || true)"

export PATH=$CUDA_HOME/bin:$PATH

# Versao do nccl-tests: commit ou tag a fixar. Vazio = ramo principal (o commit usado fica registrado no resumo).
NCCL_TESTS_REF=""

cd "$BASE_DIR/benchmark"
if [ ! -d "nccl-tests/.git" ]; then
    rm -rf nccl-tests
    if ! git clone https://github.com/NVIDIA/nccl-tests.git &>> "$LOG_FILE"; then
        dep_record "nccl-tests" "codigo-fonte" "copia local ou acesso ao GitHub" "git clone falhou: $(tail -n1 "$LOG_FILE")" FALTANDO
        log "ERRO: DEPENDENCIA FALTANDO: nao foi possivel baixar o nccl-tests do GitHub."
        exit 1
    fi
fi

cd nccl-tests
git fetch --all --tags &>> "$LOG_FILE" || log "AVISO: git fetch falhou; usando a copia local do nccl-tests."
if [ -n "$NCCL_TESTS_REF" ]; then
    if ! git checkout -q "$NCCL_TESTS_REF" &>> "$LOG_FILE"; then
        log "ERRO: referencia '$NCCL_TESTS_REF' do nccl-tests nao encontrada."
        exit 1
    fi
else
    DEFAULT_BRANCH=$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##' || true)
    git checkout -q "${DEFAULT_BRANCH:-master}" &>> "$LOG_FILE" || true
    git pull --ff-only &>> "$LOG_FILE" || true
fi
NCCL_TESTS_COMMIT=$(git rev-parse --short HEAD)
log "nccl-tests: commit $NCCL_TESTS_COMMIT (referencia: ${NCCL_TESTS_REF:-ramo principal})"

# Forca compilacao SEM MPI. 
# Como o teste e local (8 GPUs na mesma placa mae), o MPI causa mais problemas do que ajuda na compilacao.
log "Compilando nccl-tests (Modo Single-Node, sem MPI)..."
# Compila para a arquitetura das GPUs instaladas (ex.: L40S = 8.9 -> sm_89; RTX PRO 6000 Blackwell = 12.0 -> sm_120),
# usando o CUDA e a NCCL instalados pelo Modulo 1
NVCC_GENCODE=""
for cc in $(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | tr -d ' .' | sort -u); do
    [[ "$cc" =~ ^[0-9]+$ ]] && NVCC_GENCODE="${NVCC_GENCODE:+$NVCC_GENCODE }-gencode=arch=compute_${cc},code=sm_${cc}"
done
MAKE_ARGS=(CUDA_HOME="$CUDA_HOME" NCCL_HOME=/usr)
if [ -n "$NVCC_GENCODE" ]; then
    MAKE_ARGS+=(NVCC_GENCODE="$NVCC_GENCODE")
    log "Arquitetura(s) das GPUs para compilacao: $NVCC_GENCODE"
else
    log "AVISO: nao foi possivel detectar a arquitetura das GPUs; usando as arquiteturas padrao do nccl-tests."
fi
if make clean &>> "$LOG_FILE" && make "${MAKE_ARGS[@]}" &>> "$LOG_FILE"; then
    log "Compilacao concluida com sucesso."
    dep_record "nccl-tests" "compilacao" "compila com CUDA e NCCL instalados" "ok (commit $NCCL_TESTS_COMMIT)" OK
else
    dep_record "nccl-tests" "compilacao" "compila com CUDA e NCCL instalados" "$(grep -iE "error|fatal" "$LOG_FILE" | tail -n 2 | tr '\n' ' ')" FALTANDO
    log "ERRO: DEPENDENCIA FALTANDO: falha na compilacao do nccl-tests. Verifique o log: $LOG_FILE"
    exit 1
fi
# O binario precisa encontrar a NCCL e o runtime do CUDA ao executar
if ! dep_ldd "nccl-tests" "$PWD/build/all_reduce_perf"; then
    log "ERRO: DEPENDENCIA FALTANDO: $(dep_faltando "nccl-tests")"
    exit 1
fi

# Banda minima aceitavel: busbw (GB/s) da maior mensagem testada na rodada oficial (P2P desabilitado).
# 0 = apenas registra a banda, sem reprovar por desempenho (reprova somente por corrupcao de dados).
MIN_BUSBW_GBPS=0
# Tempo maximo da rodada de diagnostico com P2P habilitado (pode travar em plataformas com ACS/IOMMU)
P2P_TIMEOUT=600

# Perfil da GPU: com NVSwitch, a rodada com P2P usa o NVLink e passa a ser oficial para o NVLink
perfil_carregar || true
NVLINK_OFICIAL=false
if [ "${PERFIL_NVLINK:-}" = "nvswitch" ]; then
    NVLINK_OFICIAL=true
elif [ "${PERFIL_ID:-generico}" = "generico" ] && timeout 60 nvidia-smi -q 2>/dev/null | grep -A 2 "^    Fabric" | grep -qE "State *: *Completed"; then
    NVLINK_OFICIAL=true   # sem perfil, mas o driver informa NVSwitch (fabric concluido)
fi
NVLINK_FALHA=""
TRANSPORTE=""
log "Perfil da GPU: ${PERFIL_ID:-generico} | NVLink: ${PERFIL_NVLINK:-nao informado} | rodada com NVLink oficial: $NVLINK_OFICIAL"

# Quantidade de GPUs do teste (o orquestrador repassa a opcao -n em HOMOLOG_GPUS)
NGPUS="${HOMOLOG_GPUS:-8}"

NCCL_OUT_P2P="$BASE_DIR/benchmark/nccl_allreduce_p2p.txt"
NCCL_OUT="$BASE_DIR/benchmark/nccl_allreduce_nop2p.txt"
NCCL_SUMMARY="$BASE_DIR/benchmark/nccl_resumo.txt"
MOTIVOS=()

# Le uma saida do all_reduce_perf e preenche A_PEAK, A_WRONG, A_OOB, A_AVG e A_INTEG
analyze_nccl() {
    local f="$1"
    # Localiza as colunas pelo cabecalho (busbw fora-do-lugar e todas as colunas #wrong)
    read -r A_PEAK A_WRONG < <(awk '
        /#wrong/ && !h { for (i = 1; i <= NF; i++) { if ($i == "busbw" && !bw) bw = i - 1; if ($i == "#wrong") w[++n] = i - 1 } h = 1; next }
        h && $1 ~ /^[0-9]+$/ { last = $bw; for (k = 1; k <= n; k++) if ($w[k] ~ /^[0-9]+$/ && $w[k] + 0 > 0) bad++ }
        END { printf "%s %d\n", (last == "" ? "NA" : last), bad + 0 }' "$f")
    A_OOB=$(grep -E "^# *Out of bounds values" "$f" || true)
    A_AVG=$(grep -E "^# *Avg bus bandwidth" "$f" | awk -F: '{gsub(/ /, "", $2); print $2}' || true)
    if [ -z "$A_OOB" ]; then
        A_INTEG="NAO VERIFICADA"
    elif ! echo "$A_OOB" | grep -qE ":[[:space:]]*0[[:space:]]+OK" || [ "$A_WRONG" -gt 0 ]; then
        A_INTEG="CORROMPIDA"
    else
        A_INTEG="OK"
    fi
}

# ==============================================================================
# Rodada 1/2: P2P habilitado
#  - servidor com NVSwitch: oficial para o NVLink (falha = INCONCLUSIVO, com a linha "NVLINK FALHOU")
#  - demais: diagnostico (travamento/indisponibilidade apenas registrados)
# ==============================================================================
P2P_RC=0
if [ "$NVLINK_OFICIAL" = true ]; then
    log "Rodada 1/2: all_reduce_perf com P2P/NVLink habilitado (oficial para o NVLink neste servidor; falha = INCONCLUSIVO; timeout ${P2P_TIMEOUT}s)..."
    # NCCL_DEBUG=INFO registra o transporte usado (P2P/NVLS = NVLink); as linhas INFO ficam so no arquivo
    env -u NCCL_P2P_DISABLE NCCL_DEBUG=INFO NCCL_DEBUG_SUBSYS=INIT,GRAPH timeout -k 30 "$P2P_TIMEOUT" ./build/all_reduce_perf -b 8 -e 4G -f 2 -g "$NGPUS" > "$NCCL_OUT_P2P" 2>&1 || P2P_RC=$?
    grep -v " NCCL INFO " "$NCCL_OUT_P2P" || true
    TRANSPORTE=$( { grep -oE "via (P2P/[A-Za-z]+|NVLS|SHM|NET/[A-Za-z0-9_]+)" "$NCCL_OUT_P2P" || true; } | sed 's/^via //' | sort | uniq -c | awk '{ printf "%s%s (%s)", (n++ ? ", " : ""), $2, $1 }')
else
    log "Rodada 1/2: all_reduce_perf com P2P habilitado (diagnostico, timeout ${P2P_TIMEOUT}s)..."
    env -u NCCL_P2P_DISABLE timeout -k 30 "$P2P_TIMEOUT" ./build/all_reduce_perf -b 8 -e 4G -f 2 -g "$NGPUS" 2>&1 | tee "$NCCL_OUT_P2P" || P2P_RC=$?
fi

P2P_BUSBW="N/A"
P2P_ERR=$( { grep -v " NCCL INFO " "$NCCL_OUT_P2P" || true; } | { grep -m1 -iE "error|failed|abort" || true; } | head -c 200)
if [ "$P2P_RC" -eq 124 ] || [ "$P2P_RC" -eq 137 ]; then
    P2P_STATUS="INDISPONIVEL (travou e foi encerrado apos ${P2P_TIMEOUT}s)"
    NVLINK_FALHA="a rodada com NVLink travou e foi encerrada apos ${P2P_TIMEOUT}s"
elif [ "$P2P_RC" -ne 0 ]; then
    P2P_STATUS="INDISPONIVEL (falhou com codigo $P2P_RC)"
    NVLINK_FALHA="a rodada com NVLink falhou (codigo $P2P_RC)${P2P_ERR:+: $P2P_ERR}"
else
    analyze_nccl "$NCCL_OUT_P2P"
    P2P_BUSBW="$A_PEAK"
    case "$A_INTEG" in
        CORROMPIDA)
            P2P_STATUS="CONCLUIDO COM CORRUPCAO DE DADOS"
            if [ "$NVLINK_OFICIAL" = true ]; then
                NVLINK_FALHA="corrupcao de dados na rodada com NVLink: ${A_OOB:-sem linha de verificacao}; $A_WRONG tamanho(s) de mensagem com #wrong > 0"
            else
                MOTIVOS+=("Corrupcao de dados entre GPUs na rodada com P2P: ${A_OOB:-sem linha de verificacao}; $A_WRONG tamanho(s) de mensagem com #wrong > 0.")
            fi ;;
        "NAO VERIFICADA")
            P2P_STATUS="INCOMPLETO (saida sem linha de verificacao)"
            NVLINK_FALHA="a rodada com NVLink terminou sem a linha de verificacao dos dados (teste incompleto)" ;;
        *)
            P2P_STATUS="OK (0 valores incorretos)" ;;
    esac
fi
# Fora dos servidores com NVSwitch, a rodada com P2P e so diagnostico: nao gera falha de NVLink
[ "$NVLINK_OFICIAL" = true ] || NVLINK_FALHA=""
if [ -n "$NVLINK_FALHA" ]; then P2P_STATUS="FALHOU NO USO DO NVLINK - $P2P_STATUS"; fi
log "Rodada 1/2 (P2P habilitado): $P2P_STATUS | busbw da maior mensagem: $P2P_BUSBW GB/s${TRANSPORTE:+ | transporte NCCL: $TRANSPORTE}"

# ==============================================================================
# Rodada 2/2: P2P desabilitado (criterio oficial de aprovacao)
# ==============================================================================
log "Rodada 2/2: all_reduce_perf com P2P desabilitado (criterio oficial)..."
if NCCL_P2P_DISABLE=1 ./build/all_reduce_perf -b 8 -e 4G -f 2 -g "$NGPUS" | tee "$NCCL_OUT"; then
    log "Rodada 2/2 executada ate o fim."
else
    log "ERRO: Falha na execucao do all_reduce_perf (P2P desabilitado)."
    exit 1
fi

log "--- Avaliacao do resultado NCCL ---"
analyze_nccl "$NCCL_OUT"
PEAK_BUSBW="$A_PEAK"
AVG_BUSBW="$A_AVG"
case "$A_INTEG" in
    "NAO VERIFICADA")
        MOTIVOS+=("Teste incompleto (P2P desabilitado): linha 'Out of bounds values' ausente na saida.")
        INTEGRIDADE="NAO VERIFICADA" ;;
    CORROMPIDA)
        MOTIVOS+=("Corrupcao de dados entre GPUs (P2P desabilitado): $A_OOB; $A_WRONG tamanho(s) de mensagem com #wrong > 0.")
        INTEGRIDADE="CORROMPIDA" ;;
    *)
        INTEGRIDADE="OK (0 valores incorretos)" ;;
esac

if ! [[ "$PEAK_BUSBW" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    MOTIVOS+=("Nao foi possivel ler a banda (busbw) da maior mensagem.")
elif awk -v b="$PEAK_BUSBW" -v m="$MIN_BUSBW_GBPS" 'BEGIN { exit !(m > 0 && b < m) }'; then
    MOTIVOS+=("Banda abaixo do minimo: $PEAK_BUSBW GB/s < $MIN_BUSBW_GBPS GB/s.")
fi

if [ "${#MOTIVOS[@]}" -eq 0 ]; then RESULT="APROVADO"; else RESULT="REPROVADO"; fi

{
    echo "=================================================="
    echo "RESUMO DO TESTE NCCL (all_reduce_perf)"
    echo "Host: $(hostname) | Data: $(date)"
    echo "GPUs: $NGPUS | nccl-tests: commit $NCCL_TESTS_COMMIT (referencia: ${NCCL_TESTS_REF:-ramo principal})"
    if [ "$NVLINK_OFICIAL" = true ]; then
        echo "Rodada 1 - P2P/NVLink habilitado (oficial para o NVLink; falha = INCONCLUSIVO, nao reprova):"
        echo "  Perfil da GPU: ${PERFIL_ID:-generico}"
        echo "  Transporte NCCL detectado: ${TRANSPORTE:-nao identificado no log}"
    else
        echo "Rodada 1 - P2P habilitado (diagnostico, nao reprova se indisponivel):"
    fi
    echo "  Status: $P2P_STATUS"
    echo "  Banda (busbw) da maior mensagem: $P2P_BUSBW GB/s"
    echo "Rodada 2 - P2P desabilitado (criterio oficial):"
    echo "  Banda (busbw) da maior mensagem: $PEAK_BUSBW GB/s (minimo exigido: $MIN_BUSBW_GBPS GB/s; 0 = sem limite)"
    echo "  Banda media (Avg bus bandwidth): ${AVG_BUSBW:-N/A} GB/s"
    echo "  Integridade dos dados: $INTEGRIDADE"
    echo "RESULTADO: $RESULT"
    for m in "${MOTIVOS[@]}"; do echo "  - $m"; done
    if [ -n "$NVLINK_FALHA" ]; then echo "NVLINK FALHOU: $NVLINK_FALHA"; fi
    echo "=================================================="
} > "$NCCL_SUMMARY"

while IFS= read -r line; do log "$line"; done < "$NCCL_SUMMARY"

if [ "$RESULT" = "REPROVADO" ]; then
    exit 3
fi
