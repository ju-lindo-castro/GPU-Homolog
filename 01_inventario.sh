#!/bin/bash
# Modulo 1: Inventario e Preparacao do Ambiente (v18 - timeouts em nvidia-smi/ipmitool/docker, sem loop de reboot quando o modulo do driver nao carrega, auditoria completa, correcoes da revisao + Perfil da GPU (perfis_gpu.conf): driver/CUDA minimos, NVSwitch, PCIe, NVLink, MIG e potencia por modelo + Verificacao de dependencias de cada componente (lib_dependencias.sh), Driver NVIDIA automatico, Fabric Manager (NVSwitch), reparo do sistema de pacotes, DCGM 4, CUDA/NCCL alinhados ao driver, Docker/NVIDIA Container Toolkit, Auditoria PCIe e de GPUs)
# Codigos de saida: 0 = concluido | 1 = falha critica ou servidor em uso | 4 = driver NVIDIA (ou driver + Fabric Manager) instalado, reboot necessario
# ATENCAO: altera o sistema (pacotes, servicos, kernel e reboot). Use somente em servidor dedicado ao teste.

# Diretorio do usuario real: rodando com sudo, o Ubuntu define HOME=/root (o orquestrador ja passa o HOME certo)
if [ "${HOME:-}" = "/root" ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
fi
BASE_DIR="$HOME/homologacao"
mkdir -p "$BASE_DIR"/{inventario,dcgm,stress,benchmark,logs}
# Logs de erro das instalacoes: ficam junto da homologacao e entram no pacote final
ERR_DIR="$BASE_DIR/logs/01_instalacoes"
mkdir -p "$ERR_DIR"

# Quantidade de GPUs que o servidor deve ter (padrao da homologacao)
EXPECTED_GPUS="${HOMOLOG_GPUS:-8}"   # o orquestrador repassa a opcao -n

LOG_FILE="$BASE_DIR/01_inventario_log_de_execucao.txt"
> "$LOG_FILE"

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

log "--- Iniciando Script de Inventario (v17) ---"

# Biblioteca de verificacao de dependencias (fica no mesmo diretorio dos modulos)
DEP_LIB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)/lib_dependencias.sh"
if [ ! -f "$DEP_LIB" ]; then
    log "ERRO: $DEP_LIB nao encontrado. Baixe o pacote completo do GPU-Homolog (todos os arquivos no mesmo diretorio)."
    exit 1
fi
# shellcheck source=lib_dependencias.sh
. "$DEP_LIB"
DEP_LOG_DIR="$ERR_DIR"   # logs do apt da biblioteca de dependencias

# Limites de tempo: uma GPU travada pode deixar o nvidia-smi (e outras ferramentas) sem resposta para sempre
NVSMI_TIMEOUT="${NVSMI_TIMEOUT:-60}"      # cada chamada do nvidia-smi
COLLECT_TIMEOUT="${COLLECT_TIMEOUT:-120}" # cada coleta do inventario (inclui o SEL do BMC)
CONTAINER_TIMEOUT=300                     # teste de GPUs no container (pode incluir o download da imagem)
nvsmi() { run_bounded "$NVSMI_TIMEOUT" nvidia-smi "$@"; }   # para de esperar mesmo com o nvidia-smi preso no driver

# Espaco livre minimo na raiz para os pacotes (CUDA Toolkit, DCGM, Docker): abaixo disso, so aviso
MIN_ROOT_FREE_GB=25

# ==============================================================================
# Trava de seguranca: o GPU-Homolog altera o sistema (pacotes, servicos, kernel e reboot)
# e so deve rodar em servidor dedicado ao teste. Aborta se as GPUs ou o Docker estiverem em uso.
# Para ignorar (por sua conta e risco): HOMOLOG_IGNORAR_TRAVA=1
# ==============================================================================
if [ -z "${HOMOLOG_IGNORAR_TRAVA:-}" ]; then
    GPU_APPS=""
    command -v nvidia-smi &> /dev/null && GPU_APPS=$(nvsmi --query-compute-apps=pid,process_name --format=csv,noheader 2>/dev/null | awk -F', *' '$1 ~ /^[0-9]+$/' | tr '\n' ';')   # so linhas com PID: erros do nvidia-smi e "[N/A]" (GPU pendente de reset) nao contam
    RUNNING_CTRS=""
    command -v docker &> /dev/null && RUNNING_CTRS=$(sudo docker ps -q 2>/dev/null | wc -l | tr -d ' ')
    if [ -n "$GPU_APPS" ] || [ "${RUNNING_CTRS:-0}" -gt 0 ]; then
        log "NAO EXECUTADO: servidor em uso (processos nas GPUs: ${GPU_APPS:-nenhum} | containers ativos: ${RUNNING_CTRS:-0}). O GPU-Homolog altera o sistema e so deve rodar em servidor dedicado ao teste. Para ignorar a trava: HOMOLOG_IGNORAR_TRAVA=1."
        exit 1
    fi
fi

# Cada execucao comeca um registro novo de dependencias ($BASE_DIR/inventario/dependencias.txt)
dep_reset

# ==============================================================================
# Preparacao do sistema de pacotes (Ubuntu limpo)
# ==============================================================================
PKG_BROKEN=false

# Mensagem de erro de instalacao: a causa (linhas de erro), nao apenas o fim do log
pkg_err() {
    local f="$1" e
    if [ "$PKG_BROKEN" = true ]; then
        echo "sistema de pacotes quebrado (ver AVISO DE SOFTWARE no inicio do log)"
        return
    fi
    e=$(grep -iE "^E:|error|erro|failed|falh" "$f" 2>/dev/null | grep -v "^ *$" | head -n 3 | tr '\n' ' ' | head -c 400)
    [ -z "$e" ] && e=$(tr '\n' ' ' < "$f" 2>/dev/null | tail -c 250)
    echo "$e"
}

# Pacotes com instalacao pendente ou com erro (estados diferentes de ii/rc)
broken_packages() {
    dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 !~ /^(ii|rc|un|pn|hi)$/ {print $2}'
}

# 1. Atualizacoes automaticas do Ubuntu: travam o apt e instalam kernel novo no meio do teste
log "Etapa: Desativacao das atualizacoes automaticas (unattended-upgrades/apt-daily) - Iniciado"
for unit in unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service; do
    sudo systemctl stop "$unit" &>/dev/null || true
    sudo systemctl disable "$unit" &>/dev/null || true
done
log "Etapa: Desativacao das atualizacoes automaticas - Finalizado"

# 2. Aguarda o fim de instalacoes em andamento (ate APT_LOCK_WAIT segundos)
APT_LOCK_WAIT=600
waited=0
while pgrep -x "apt|apt-get|dpkg|unattended-upgr|aptd" &>/dev/null && [ "$waited" -lt "$APT_LOCK_WAIT" ]; do
    [ "$waited" -eq 0 ] && log "Etapa: Sistema de pacotes - aguardando o fim de uma instalacao em andamento (ate ${APT_LOCK_WAIT}s)..."
    sleep 10; waited=$((waited + 10))
done

log "Etapa: Preparacao base do sistema (apt-utils e correcao Java/Manpages) - Iniciado"
sudo apt-get update -y &>/dev/null || true

if ! dpkg -s "apt-utils" >/dev/null 2>&1; then
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y apt-utils &>/dev/null || true
fi

if [ ! -d "/usr/share/man/man1" ]; then
    sudo mkdir -p /usr/share/man/man1
fi

# 3. Conclui instalacoes interrompidas, registrando a saida completa
PKG_LOG="$BASE_DIR/inventario/pacotes_reparo.log"
{
    echo "### dpkg --configure -a"; sudo DEBIAN_FRONTEND=noninteractive dpkg --configure -a 2>&1
    echo "### apt-get --fix-broken install"; sudo DEBIAN_FRONTEND=noninteractive apt-get --fix-broken install -y 2>&1
} > "$PKG_LOG"
log "Etapa: Preparacao base do sistema - Finalizado"

# 4. Se continuar quebrado: pacotes de um kernel mais novo que o em uso sao removidos e o
#    kernel e travado (o servidor segue no kernel atual, onde o driver NVIDIA funciona).
BROKEN=$(broken_packages)
if [ -n "$BROKEN" ]; then
    RUNNING_KVER=$(uname -r)
    RUNNING_KBASE="${RUNNING_KVER%-*}"   # ex.: 6.8.0-50 (o pacote comum de headers nao tem o sufixo -generic)
    log "Etapa: Reparo do sistema de pacotes - Pacotes com erro: $(echo "$BROKEN" | tr '\n' ' ')"
    KERNEL_BROKEN=""; OTHER_BROKEN=""
    for p in $BROKEN; do
        if [[ "$p" =~ ^linux-(image|headers|modules|modules-extra|signed-image|tools|cloud-tools|objects|signatures|generic|image-generic|headers-generic)(-|$) ]] && ! [[ "$p" =~ (^|-)${RUNNING_KBASE//./\\.}(-|$) ]]; then
            KERNEL_BROKEN="$KERNEL_BROKEN $p"
        else
            OTHER_BROKEN="$OTHER_BROKEN $p"
        fi
    done
    if [ -n "$KERNEL_BROKEN" ] && [ -z "$OTHER_BROKEN" ]; then
        # Evidencia da causa (normalmente a compilacao do modulo NVIDIA via DKMS para o kernel novo)
        {
            echo "### Kernel em uso: $RUNNING_KVER | Pacotes de kernel com erro:$KERNEL_BROKEN"
            echo "### dkms status"; dkms status 2>&1
            for mk in /var/lib/dkms/*/*/*/*/log/make.log /var/lib/dkms/*/*/build/make.log; do
                [ -f "$mk" ] && { echo "### $mk (ultimas linhas)"; tail -n 30 "$mk"; }
            done
        } >> "$PKG_LOG" 2>&1
        DKMS_ERR=$(dkms status 2>/dev/null | grep -iE "error|fail|broken|warning" | head -n 2 | tr '\n' ' ')
        log "Etapa: Reparo do sistema de pacotes - Kernel diferente do em uso ($RUNNING_KVER) com instalacao quebrada${DKMS_ERR:+ (DKMS: $DKMS_ERR)}. Removendo:$KERNEL_BROKEN"
        if sudo DEBIAN_FRONTEND=noninteractive apt-get purge -y $KERNEL_BROKEN >> "$PKG_LOG" 2>&1 \
            || sudo DEBIAN_FRONTEND=noninteractive dpkg --purge --force-depends $KERNEL_BROKEN >> "$PKG_LOG" 2>&1; then
            # Trava os metapacotes do kernel para nao reinstalar o kernel novo durante o teste
            KMETA=$(dpkg-query -W -f='${Package}\n' 'linux-generic*' 'linux-image-generic*' 'linux-headers-generic*' 2>/dev/null)
            [ -n "$KMETA" ] && sudo apt-mark hold $KMETA >> "$PKG_LOG" 2>&1
            sudo DEBIAN_FRONTEND=noninteractive dpkg --configure -a >> "$PKG_LOG" 2>&1
            sudo DEBIAN_FRONTEND=noninteractive apt-get --fix-broken install -y >> "$PKG_LOG" 2>&1
        fi
    fi
    BROKEN=$(broken_packages)
    if [ -n "$BROKEN" ]; then
        PKG_BROKEN=true
        CAUSE=$(grep -iE "^E:|error processing|dpkg: error|erro ao processar|returned error" "$PKG_LOG" | grep -v "^ *$" | head -n 2 | tr '\n' ' ' | head -c 300)
        log "AVISO DE SOFTWARE: sistema de pacotes quebrado; instalacoes via apt vao falhar (CUDA, NCCL, Docker etc.). Pacotes com erro: $(echo "$BROKEN" | tr '\n' ' ')| Causa: ${CAUSE:-ver $PKG_LOG}"
    else
        log "Etapa: Reparo do sistema de pacotes - Finalizado (sistema de pacotes consistente; detalhes em $PKG_LOG)"
    fi
fi

# ==============================================================================
# Dependencias do sistema base: sistema de pacotes, espaco em disco, ferramentas e acesso aos repositorios
# ==============================================================================
log "--- Verificacao de dependencias: sistema base ---"
BROKEN=$(broken_packages)
if [ -z "$BROKEN" ]; then
    dep_record "Sistema base" "sistema de pacotes (dpkg)" "sem pacotes com erro" "consistente" OK
else
    dep_record "Sistema base" "sistema de pacotes (dpkg)" "sem pacotes com erro" "pacotes com erro: $(echo "$BROKEN" | tr '\n' ' ')" FALTANDO
fi
dep_disk "Sistema base" "pacotes (CUDA Toolkit, DCGM, Docker)" / "$MIN_ROOT_FREE_GB" AVISO

# Ferramenta usada pela homologacao: instala o pacote se faltar (registro em dependencias.txt)
check_and_install() { dep_cmd "Sistema base" "$1" "$2" || true; }

check_and_install "wget" "wget"
check_and_install "curl" "curl"
check_and_install "lspci" "pciutils"
check_and_install "ipmitool" "ipmitool"
check_and_install "lscpu" "util-linux"
check_and_install "dmidecode" "dmidecode"
check_and_install "gpg" "gnupg2"

# Acesso aos enderecos usados pelas instalacoes e testes. Falha = aviso: um proxy pode bloquear
# o teste e liberar o uso real; se a etapa que usa o endereco falhar, a causa fica registrada.
dep_url "Sistema base" "repositorio NVIDIA CUDA" "https://developer.download.nvidia.com/compute/cuda/repos/" || true
dep_url "Sistema base" "repositorio NVIDIA Container Toolkit" "https://nvidia.github.io/libnvidia-container/gpgkey" || true
dep_url "Sistema base" "GitHub (nccl-tests)" "https://github.com" || true
dep_url "Sistema base" "Docker Hub (imagem do vLLM)" "https://registry-1.docker.io/v2/" || true
dep_url "Sistema base" "Hugging Face (modelo e dataset do vLLM)" "https://huggingface.co" || true

# BMC: sem os modulos IPMI do kernel, o ipmitool nao le o SEL e os eventos do BMC somem do relatorio sem aviso
log "--- Verificacao de dependencias: BMC/IPMI ---"
if command -v ipmitool &> /dev/null; then
    dep_kmod "BMC/IPMI" ipmi_devintf AVISO || true
    dep_kmod "BMC/IPMI" ipmi_si AVISO || true
    dep_check "BMC/IPMI" "acesso ao BMC (ipmitool sel info)" "responde" AVISO timeout 60 sudo ipmitool sel info || true
fi

# ==============================================================================
# Perfil da GPU (perfis_gpu.conf): antes do driver, pelo ID PCI; confirmado pelo nome apos o driver
# ==============================================================================
log "--- Perfil da GPU ---"
perfil_detectar
log "Perfil da GPU (deteccao inicial): $(perfil_resumo)"
[ -n "$PERFIL_AVISO" ] && log "Perfil da GPU (deteccao inicial): $PERFIL_AVISO"

# ==============================================================================
# Repositorio oficial NVIDIA (CUDA) - usado pelo CUDA Toolkit, NCCL e DCGM
# ==============================================================================
log "Etapa: Repositorio NVIDIA CUDA (cuda-keyring) - Iniciado"
if dpkg -s cuda-keyring &>/dev/null; then
    log "Etapa: Repositorio NVIDIA CUDA (cuda-keyring) - Finalizado (Ja configurado)"
else
    distribution=$(. /etc/os-release;echo $ID$VERSION_ID | sed -e 's/\.//g')
    case "$(uname -m)" in aarch64) CUDA_ARCH="sbsa" ;; *) CUDA_ARCH="x86_64" ;; esac
    KEYRING_DEB=$(mktemp --suffix=.deb)
    if wget -q "https://developer.download.nvidia.com/compute/cuda/repos/$distribution/$CUDA_ARCH/cuda-keyring_1.1-1_all.deb" -O "$KEYRING_DEB" \
        && sudo dpkg -i "$KEYRING_DEB" &>$ERR_DIR/err_keyring.log; then
        sudo apt-get update -y &>/dev/null || true
        log "Etapa: Repositorio NVIDIA CUDA (cuda-keyring) - Finalizado (Configurado com sucesso)"
    else
        log "Etapa: Repositorio NVIDIA CUDA (cuda-keyring) - Erro: Falha ao configurar o repositorio para '$distribution/$CUDA_ARCH'."
    fi
    rm -f "$KEYRING_DEB"
fi
if dpkg -s cuda-keyring &>/dev/null; then
    dep_record "Sistema base" "repositorio NVIDIA CUDA (cuda-keyring)" "configurado" "$(dpkg-query -W -f='${Version}' cuda-keyring 2>/dev/null)" OK
else
    dep_record "Sistema base" "repositorio NVIDIA CUDA (cuda-keyring)" "configurado" "ausente (driver, CUDA, NCCL e DCGM dependem dele)" FALTANDO
fi

# ==============================================================================
# Driver NVIDIA: instalado automaticamente (open kernel modules) quando ausente.
# Codigo de saida 4 = driver instalado ou pendente: REBOOT necessario.
# ==============================================================================
DRIVER_PIN=""          # opcional: fixa um branch do driver (ex.: 580); vazio = mais recente do repositorio
DRIVER_LOAD_MARKER="/var/lib/gpu-homolog/driver_reboot"   # reboot ja feito para carregar o driver (evita loop)
REBOOT_COUNTDOWN=60    # segundos de aviso antes do reboot (Ctrl+C cancela)

request_reboot() {
    log "=================================================================="
    log "REBOOT NECESSARIO: $1"
    log "Depois que o servidor voltar, execute novamente o MESMO comando para continuar a homologacao."
    log "=================================================================="
    if [ -n "$HOMOLOG_ORQUESTRADOR" ]; then
        exit 4   # o orquestrador registra o relatorio e faz o reboot
    fi
    log "ATENCAO: o servidor sera REINICIADO em ${REBOOT_COUNTDOWN}s. Pressione Ctrl+C para cancelar."
    sleep "$REBOOT_COUNTDOWN" && sudo reboot
    exit 4
}

log "Etapa: Verificacao NVIDIA Driver (nvidia-smi) - Iniciado"
PCI_NV=$(lspci -d 10de: -nn 2>/dev/null | grep -cE "\[(0300|0302)\]" || true)
if command -v nvidia-smi &> /dev/null && nvsmi -L &> /dev/null; then
    log "Etapa: Verificacao NVIDIA Driver (nvidia-smi) - Finalizado (driver $(nvsmi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1))"
    sudo rm -f "$DRIVER_LOAD_MARKER"
elif command -v nvidia-smi &> /dev/null && dpkg -s nvidia-open &> /dev/null && [ ! -e /proc/driver/nvidia/version ]; then
    # Driver instalado, mas o modulo do kernel nao esta carregado: tenta carregar antes de pedir reboot
    log "Etapa: Verificacao NVIDIA Driver (nvidia-smi) - Aviso: driver instalado, mas o modulo do kernel nao esta carregado. Tentando carregar (modprobe nvidia)..."
    MODPROBE_ERR=$(sudo modprobe nvidia 2>&1)
    if [ -e /proc/driver/nvidia/version ] && nvsmi -L &> /dev/null; then
        log "Etapa: Verificacao NVIDIA Driver (nvidia-smi) - Finalizado (modulo carregado com modprobe, sem reboot)"
        sudo rm -f "$DRIVER_LOAD_MARKER"
    else
        # Causa provavel: Secure Boot (modulo sem assinatura reconhecida) ou falha de compilacao no DKMS
        SB_STATE=$(mokutil --sb-state 2>/dev/null | head -n1)
        DKMS_STATE=$(dkms status 2>/dev/null | grep -i nvidia | tr '\n' ';' | head -c 300)
        CAUSA="${MODPROBE_ERR:-modprobe sem mensagem}; Secure Boot: ${SB_STATE:-nao verificavel}; DKMS: ${DKMS_STATE:-nenhum modulo nvidia registrado}"
        echo "$CAUSA" > "$ERR_DIR/err_driver_load.log"
        if [ -f "$DRIVER_LOAD_MARKER" ]; then
            log "NAO EXECUTADO: o driver NVIDIA esta instalado, mas o modulo do kernel nao carrega mesmo apos reiniciar ($CAUSA). Se o Secure Boot estiver habilitado, desabilite-o na BIOS; se o DKMS falhou, verifique os headers do kernel em uso."
            exit 1
        fi
        log "Etapa: Verificacao NVIDIA Driver (nvidia-smi) - o modulo nao carregou ($CAUSA)."
        sudo mkdir -p "$(dirname "$DRIVER_LOAD_MARKER")" && sudo touch "$DRIVER_LOAD_MARKER"
        request_reboot "o driver NVIDIA esta instalado, mas o modulo do kernel nao carregou; reiniciar costuma resolver (uma tentativa)."
    fi
elif command -v nvidia-smi &> /dev/null; then
    # Driver carregado mas sem resposta: possivel GPU caida, tratado pela auditoria e pelo Modulo 2
    ERR=$(nvsmi -L 2>&1 | tr '\n' ' ' | head -c 200)
    log "Etapa: Verificacao NVIDIA Driver (nvidia-smi) - Erro: driver instalado, mas o nvidia-smi falhou: $ERR"
else
    log "Etapa: Verificacao NVIDIA Driver (nvidia-smi) - Ausente. $PCI_NV GPU(s) NVIDIA no barramento PCIe."
    if [ "$PCI_NV" -eq 0 ]; then
        log "Falha Critica: nenhuma GPU NVIDIA encontrada no barramento PCIe. Abortando."
        exit 1
    fi
    # Pre-requisitos: o modulo do kernel e compilado via DKMS para o kernel em uso
    log "--- Verificacao de dependencias: driver NVIDIA (pre-requisitos) ---"
    dep_pkg "Driver NVIDIA" "linux-headers-$(uname -r)" || true
    dep_cmd "Driver NVIDIA" gcc gcc || true
    dep_cmd "Driver NVIDIA" make make || true
    dep_cmd "Driver NVIDIA" dkms dkms || true
    if command -v mokutil &> /dev/null && mokutil --sb-state 2>/dev/null | grep -qi "enabled"; then
        log "AVISO: Secure Boot habilitado. O modulo do driver pode nao carregar sem cadastrar a chave MOK; se isso ocorrer, desabilite o Secure Boot na BIOS."
        dep_record "Driver NVIDIA" "Secure Boot" "desabilitado" "habilitado (o modulo pode nao carregar sem cadastrar a chave MOK)" AVISO
    else
        dep_record "Driver NVIDIA" "Secure Boot" "desabilitado" "desabilitado ou nao verificavel" OK
    fi
    if [ -d "$DEP_SYSMODULE/nouveau" ]; then
        dep_record "Driver NVIDIA" "driver nouveau" "nao carregado" "carregado (o pacote nvidia-open o desativa no proximo boot)" AVISO
    fi
    log "Etapa: Instalacao do driver NVIDIA (open kernel modules) - Iniciado"
    : > $ERR_DIR/err_driver_install.log
    if [ -n "$DRIVER_PIN" ]; then
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "nvidia-driver-pinning-$DRIVER_PIN" &>>$ERR_DIR/err_driver_install.log \
            || log "Etapa: Instalacao do driver NVIDIA - Aviso: nao foi possivel fixar o branch $DRIVER_PIN."
    fi
    if sudo DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-open &>>$ERR_DIR/err_driver_install.log; then
        log "Etapa: Instalacao do driver NVIDIA (open kernel modules) - Finalizado (instalado com sucesso)"
        sudo mkdir -p "$(dirname "$DRIVER_LOAD_MARKER")" && sudo touch "$DRIVER_LOAD_MARKER"   # se o modulo nao carregar apos este reboot, nao reinicia de novo
        request_reboot "o driver NVIDIA acabou de ser instalado e so passa a funcionar apos reiniciar o servidor."
    else
        ERR=$(pkg_err $ERR_DIR/err_driver_install.log)
        log "Etapa: Instalacao do driver NVIDIA (open kernel modules) - Erro: $ERR"
        log "Falha Critica: nao foi possivel instalar o driver NVIDIA automaticamente. Instale-o manualmente e reinicie o servidor. Abortando."
        exit 1
    fi
fi

# Dependencias de execucao do driver
if command -v nvidia-smi &> /dev/null && nvsmi -L &> /dev/null; then
    dep_record "Driver NVIDIA" "modulo do kernel nvidia" "carregado" "$(v=$(grep -oE "Kernel Module[^0-9]*[0-9.]+" /proc/driver/nvidia/version 2>/dev/null | head -n1); echo "${v:-carregado}")" OK
    dep_record "Driver NVIDIA" "nvidia-smi" "responde" "$(nvsmi -L 2>/dev/null | grep -c "^GPU") GPU(s), driver $(nvsmi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1)" OK
elif command -v nvidia-smi &> /dev/null; then
    dep_record "Driver NVIDIA" "nvidia-smi" "responde" "instalado, mas sem resposta (ver auditoria de hardware)" AVISO
else
    dep_record "Driver NVIDIA" "nvidia-smi" "responde" "driver ausente" FALTANDO
fi

# ==============================================================================
# Perfil da GPU confirmado pelo nome (nvidia-smi) e driver minimo do perfil
# ==============================================================================
DRIVER_UPG_MARKER="/var/lib/gpu-homolog/driver_atualizacao"   # evita repetir a atualizacao do driver em loop
perfil_detectar
perfil_salvar
log "PERFIL DA GPU: $(perfil_resumo)"
DRV_INFO=$(nvsmi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1 | tr -d ' ')
[ -n "$DRV_INFO" ] && log "Driver NVIDIA: $DRV_INFO (branch ${DRV_INFO%%.*}; ${DRIVER_PIN:+branch fixado em $DRIVER_PIN}${DRIVER_PIN:-sem branch fixo: o mais recente do repositorio no momento da instalacao})"
[ -n "$PERFIL_AVISO" ] && log "AVISO DE PERFIL: $PERFIL_AVISO"
if [ "$PERFIL_ID" = "misto" ]; then
    log "NAO EXECUTADO: $PERFIL_ALERTA. A homologacao avalia um unico modelo de GPU por servidor."
    exit 1
fi
if [ -n "$PERFIL_DRIVER_MIN" ] && command -v nvidia-smi &> /dev/null && nvsmi -L &> /dev/null; then
    DRV_NOW=$(nvsmi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1 | tr -d ' ')
    if dep_version_ge "$DRV_NOW" "$PERFIL_DRIVER_MIN"; then
        dep_record "Driver NVIDIA" "versao minima do perfil $PERFIL_ID" ">= $PERFIL_DRIVER_MIN" "$DRV_NOW" OK
        sudo rm -f "$DRIVER_UPG_MARKER"
    elif [ ! -f "$DRIVER_UPG_MARKER" ]; then
        # Servidor dedicado ao teste: atualiza o driver pelo repositorio NVIDIA e reinicia
        log "Etapa: Driver NVIDIA - versao $DRV_NOW abaixo do minimo $PERFIL_DRIVER_MIN do perfil $PERFIL_ID (CUDA $PERFIL_CUDA_MIN). Atualizando o driver..."
        sudo mkdir -p "$(dirname "$DRIVER_UPG_MARKER")" && sudo touch "$DRIVER_UPG_MARKER"
        OPEN_ANTES=$(dpkg-query -W -f='${Version}' nvidia-open 2>/dev/null || true)
        if sudo DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-open &>$ERR_DIR/err_driver_upgrade.log; then
            if [ "$(dpkg-query -W -f='${Version}' nvidia-open 2>/dev/null || true)" != "$OPEN_ANTES" ]; then
                request_reboot "o driver NVIDIA foi atualizado para atender ao minimo do perfil $PERFIL_ID ($PERFIL_DRIVER_MIN) e so passa a funcionar apos reiniciar o servidor."
            fi
            echo "o repositorio nao tem versao mais nova do nvidia-open (instalada: ${OPEN_ANTES:-driver de outra fonte})" >> $ERR_DIR/err_driver_upgrade.log
        fi
        log "ALERTA CRITICO DE SOFTWARE: driver NVIDIA $DRV_NOW abaixo do minimo $PERFIL_DRIVER_MIN exigido pelo perfil $PERFIL_ID e a atualizacao falhou: $(pkg_err $ERR_DIR/err_driver_upgrade.log; tail -n1 $ERR_DIR/err_driver_upgrade.log)"
        dep_record "Driver NVIDIA" "versao minima do perfil $PERFIL_ID" ">= $PERFIL_DRIVER_MIN" "$DRV_NOW (atualizacao falhou)" FALTANDO
    else
        log "ALERTA CRITICO DE SOFTWARE: driver NVIDIA $DRV_NOW abaixo do minimo $PERFIL_DRIVER_MIN exigido pelo perfil $PERFIL_ID; a atualizacao automatica ja foi tentada. Instale um driver >= $PERFIL_DRIVER_MIN."
        dep_record "Driver NVIDIA" "versao minima do perfil $PERFIL_ID" ">= $PERFIL_DRIVER_MIN" "$DRV_NOW (atualizacao ja tentada)" FALTANDO
    fi
fi

# ==============================================================================
# Fabric Manager: obrigatorio em servidores com NVSwitch (HGX/DGX SXM: H100/H200/B300 SXM).
# Sem ele o CUDA nao inicializa ("system not yet initialized", erro 802).
# A versao do Fabric Manager deve ser a mesma do driver; no Blackwell ele usa tambem o NVLSM.
# ==============================================================================
FM_WAIT_MAX=600                                   # segundos maximos aguardando o fabric concluir
FM_MARKER="/var/lib/gpu-homolog/fm_realinhamento" # evita repetir o realinhamento driver + FM em loop
IS_NVSWITCH=false

# Uma linha "Estado|Status" por GPU, lida da secao Fabric do nvidia-smi -q
fabric_states() {
    nvsmi -q 2>/dev/null | awk '
        /^    Fabric *$/ { f = 1; next }
        f && /^        State/  { s = $0; sub(/.*: */, "", s) }
        f && /^        Status/ { t = $0; sub(/.*: */, "", t); print s "|" t; f = 0 }'
}
fabric_ready() {
    local st
    st=$(fabric_states)
    [ -n "$st" ] && ! echo "$st" | grep -qv "^Completed|Success$"
}
# Versao do Fabric Manager instalado (vazio se ausente)
fm_version() {
    command -v nv-fabricmanager &> /dev/null || return 0
    nv-fabricmanager --version 2>/dev/null | grep -oE "[0-9]+\.[0-9]+(\.[0-9]+)?" | head -n1
}
# Versao de um pacote no repositorio cuja versao do upstream e exatamente $2 (ex.: 580.65.06-1)
repo_version_for() {
    apt-cache madison "$1" 2>/dev/null | awk -F'|' '{gsub(/ /, "", $2); print $2}' | grep -E "^([0-9]+:)?$2(-|$)" | head -n1
}
repo_has() { apt-cache show "$1" &>/dev/null; }

if command -v nvidia-smi &> /dev/null && nvsmi -L &> /dev/null \
    && fabric_states | grep -qv "^N/A|"; then
    IS_NVSWITCH=true
fi
# O hardware detectado prevalece sobre o perfil; a divergencia e registrada.
# Com o "nvidia-smi -q" sem resposta, o estado de Fabric nao pode ser lido: nao conclui que falta NVSwitch.
NVSMI_Q_OK=true
command -v nvidia-smi &> /dev/null && { nvsmi -q > /dev/null 2>&1 || NVSMI_Q_OK=false; }
if [ "$NVSMI_Q_OK" = false ]; then
    log "AVISO DE PLATAFORMA: nvidia-smi -q sem resposta em ${NVSMI_TIMEOUT}s; estado de Fabric (NVSwitch) nao verificado. Possivel GPU travada (ver auditoria e diagnostico DCGM)."
elif [ "$PERFIL_NVSWITCH" = "sim" ] && [ "$IS_NVSWITCH" = false ] && command -v nvidia-smi &> /dev/null && nvsmi -L &> /dev/null; then
    log "ALERTA NVLINK: o perfil $PERFIL_ID exige NVSwitch, mas o driver nao informa estado de Fabric nas GPUs (NVSwitch nao detectado). NVLink e Fabric Manager nao podem ser avaliados."
elif [ "$PERFIL_NVSWITCH" = "nao" ] && [ "$IS_NVSWITCH" = true ]; then
    log "AVISO DE PERFIL: o driver informa NVSwitch (estado de Fabric), mas o perfil $PERFIL_ID nao preve NVSwitch; seguindo o hardware detectado."
fi

if [ "$IS_NVSWITCH" = true ]; then
    log "Etapa: Fabric Manager (servidor com NVSwitch) - Iniciado"
    DRV_VER=$(nvsmi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1 | tr -d ' ')
    DRV_BRANCH="${DRV_VER%%.*}"
    CC_MAJOR=$(nvsmi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | head -n1 | cut -d. -f1 | tr -d ' ')
    BLACKWELL=false; [ "${CC_MAJOR:-0}" -ge 10 ] 2>/dev/null && BLACKWELL=true

    # Dependencias de execucao, antes de instalar ou reiniciar o servico.
    # No Blackwell o Fabric Manager usa o NVLSM (Subnet Manager do NVLink), que precisa das
    # ferramentas e dos modulos InfiniBand: sem o ibstat o servico falha ("ibstat command not found").
    log "--- Verificacao de dependencias: Fabric Manager ---"
    if [ "$BLACKWELL" = true ]; then
        dep_pkg "Fabric Manager" rdma-core || true
        dep_cmd "Fabric Manager" ibstat infiniband-diags || true
        dep_kmod "Fabric Manager" ib_umad || true
        [ -d "$DEP_SYSMODULE/mlx5_core" ] && { dep_kmod "Fabric Manager" mlx5_ib || true; }
    fi

    if fabric_ready; then
        FMV=$(fm_version); log "Etapa: Fabric Manager - Finalizado (fabric concluido nas GPUs; Fabric Manager ${FMV:-versao nao identificada})"
    else
        log "Etapa: Fabric Manager - Fabric nao concluido (estado: $(fabric_states | sort | uniq -c | tr -s ' ' | tr '\n' ';')). Driver $DRV_VER, Fabric Manager instalado: $(fm_version)"
        # Pacotes complementares: NSCQ (monitoramento pelo DCGM) e, no Blackwell, NVSDM e NVLSM
        FM_EXTRA=""
        # NSCQ: prefere o pacote que tem a versao do driver; senao, o primeiro disponivel
        for p in libnvidia-nscq libnvidia-nscq-$DRV_BRANCH; do
            [ -n "$(repo_version_for "$p" "$DRV_VER")" ] && { FM_EXTRA="$p"; break; }
        done
        if [ -z "$FM_EXTRA" ]; then
            for p in libnvidia-nscq libnvidia-nscq-$DRV_BRANCH; do repo_has "$p" && { FM_EXTRA="$p"; break; }; done
        fi
        if [ "$BLACKWELL" = true ]; then
            for p in libnvsdm nvlsm; do repo_has "$p" && FM_EXTRA="$FM_EXTRA $p"; done
        fi

        # 1. Instala o Fabric Manager na versao do driver (a partir do branch 620 ele e lancado separado do driver)
        INST_FM="$(fm_version)"
        if [ -z "$INST_FM" ] || { [ "$DRV_BRANCH" -lt 620 ] 2>/dev/null && [ "$INST_FM" != "$DRV_VER" ]; }; then
            FM_SPEC=""
            if [ "$DRV_BRANCH" -ge 620 ] 2>/dev/null; then
                FM_SPEC="nvidia-fabricmanager"
            else
                for p in nvidia-fabricmanager nvidia-fabricmanager-$DRV_BRANCH; do
                    v=$(repo_version_for "$p" "$DRV_VER")
                    [ -n "$v" ] && { FM_SPEC="$p=$v"; break; }
                done
                # Biblioteca NSCQ na mesma versao, quando houver
                if [ -n "$FM_SPEC" ]; then
                    for p in $FM_EXTRA; do
                        if [[ "$p" == libnvidia-nscq* ]]; then
                            v=$(repo_version_for "$p" "$DRV_VER")
                            [ -n "$v" ] && FM_EXTRA="${FM_EXTRA/$p/$p=$v}"
                        fi
                    done
                fi
            fi
            if [ -n "$FM_SPEC" ]; then
                log "Etapa: Fabric Manager - Instalando $FM_SPEC $FM_EXTRA"
                if sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades $FM_SPEC $FM_EXTRA &>$ERR_DIR/err_fm_install.log; then
                    log "Etapa: Fabric Manager - Instalado (versao $(fm_version))"
                else
                    log "Etapa: Fabric Manager - Erro: Falha na instalacao: $(pkg_err $ERR_DIR/err_fm_install.log)"
                fi
            elif [ ! -f "$FM_MARKER" ]; then
                # 2. Sem Fabric Manager para este driver (ex.: driver de outra fonte): realinha driver + FM e reinicia
                log "Etapa: Fabric Manager - Nao ha Fabric Manager $DRV_VER no repositorio. Realinhando driver e Fabric Manager pelo repositorio NVIDIA (branch $DRV_BRANCH)..."
                sudo mkdir -p "$(dirname "$FM_MARKER")" && sudo touch "$FM_MARKER"
                repo_has "nvidia-driver-pinning-$DRV_BRANCH" && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "nvidia-driver-pinning-$DRV_BRANCH" &>$ERR_DIR/err_fm_realign.log
                if sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades nvidia-open nvidia-fabricmanager $FM_EXTRA &>>$ERR_DIR/err_fm_realign.log; then
                    sudo systemctl enable nvidia-fabricmanager &>/dev/null || true
                    request_reboot "driver NVIDIA e Fabric Manager foram realinhados na mesma versao e so passam a funcionar apos reiniciar o servidor."
                else
                    log "Etapa: Fabric Manager - Erro: falha ao realinhar driver e Fabric Manager: $(pkg_err $ERR_DIR/err_fm_realign.log)"
                fi
            else
                log "Etapa: Fabric Manager - Erro: o realinhamento de driver e Fabric Manager ja foi tentado e a versao continua divergente (driver $DRV_VER, Fabric Manager ${INST_FM:-ausente})."
            fi
        elif [ -n "$FM_EXTRA" ]; then
            sudo DEBIAN_FRONTEND=noninteractive apt-get install -y $FM_EXTRA &>$ERR_DIR/err_fm_extra.log \
                || log "Etapa: Fabric Manager - Aviso: falha ao instalar componentes ($FM_EXTRA): $(pkg_err $ERR_DIR/err_fm_extra.log)"
        fi

        # 3. Ativa (ou reinicia) o servico e aguarda o treinamento do NVLink
        if [ -n "$(fm_version)" ]; then
            if systemctl is-active --quiet nvidia-fabricmanager; then
                sudo systemctl restart nvidia-fabricmanager &>/dev/null
            else
                sudo systemctl enable --now nvidia-fabricmanager &>/dev/null
            fi
            waited=0
            while ! fabric_ready && [ "$waited" -lt "$FM_WAIT_MAX" ]; do
                sleep 10; waited=$((waited + 10))
                # Servico em falha: nao adianta esperar o tempo todo
                if [ "$waited" -ge 30 ] && systemctl is-failed --quiet nvidia-fabricmanager; then break; fi
            done
        fi

        if fabric_ready; then
            sudo rm -f "$FM_MARKER"
            log "Etapa: Fabric Manager - Finalizado (fabric concluido; Fabric Manager $(fm_version), driver $DRV_VER)"
        else
            FM_LOG_TAIL=$( { journalctl -u nvidia-fabricmanager -b --no-pager -n 4 2>/dev/null; tail -n 3 /var/log/fabricmanager.log 2>/dev/null; } | tr '\n' ' ' | tr -s ' ' | tail -c 400)
            log "NAO EXECUTADO: Fabric Manager nao concluiu o treinamento do NVLink (estado: $(fabric_states | sort -u | tr '\n' ' '); driver $DRV_VER; Fabric Manager ${INST_FM:-ausente} -> $(v=$(fm_version); echo "${v:-ausente}"); servico: $(systemctl is-active nvidia-fabricmanager 2>/dev/null || true)). Sem o fabric o CUDA nao inicializa e os testes dariam falsas reprovacoes. Log: ${FM_LOG_TAIL:-sem registros}"
        fi
    fi

    # Dependencias de execucao do Fabric Manager (estado final). Com o fabric concluido, versao ou servico
    # fora do esperado so geram aviso: o NVLink ja esta treinado e os testes podem rodar.
    FM_MISS=FALTANDO; fabric_ready && FM_MISS=AVISO
    FMV=$(fm_version)
    if [ -z "$FMV" ]; then
        dep_record "Fabric Manager" "nv-fabricmanager" "versao $DRV_VER" "ausente ou versao nao identificada" "$FM_MISS"
    elif [ "$DRV_BRANCH" -lt 620 ] 2>/dev/null && [ "$FMV" != "$DRV_VER" ]; then
        dep_record "Fabric Manager" "nv-fabricmanager" "versao $DRV_VER (igual ao driver)" "versao $FMV" "$FM_MISS"
    else
        dep_record "Fabric Manager" "nv-fabricmanager" "versao $DRV_VER" "versao $FMV" OK
    fi
    if systemctl is-active --quiet nvidia-fabricmanager 2>/dev/null; then
        dep_record "Fabric Manager" "servico nvidia-fabricmanager" "ativo" "ativo" OK
    else
        dep_record "Fabric Manager" "servico nvidia-fabricmanager" "ativo" "$(systemctl is-active nvidia-fabricmanager 2>/dev/null || echo inexistente)" "$FM_MISS"
    fi
    if [ "$BLACKWELL" = true ]; then
        # NVLSM: obrigatorio para o Fabric Manager no Blackwell. NVSDM: usado pelo DCGM para monitorar os NVSwitches
        if _dep_pkg_installed nvlsm; then dep_record "Fabric Manager" "pacote nvlsm" "instalado" "$(_dep_pkg_version nvlsm)" OK
        elif repo_has nvlsm; then dep_pkg "Fabric Manager" nvlsm || true
        else dep_record "Fabric Manager" "pacote nvlsm" "instalado" "ausente e indisponivel no repositorio" FALTANDO; fi
        if _dep_pkg_installed libnvsdm; then dep_record "DCGM" "pacote libnvsdm (NVSwitches)" "instalado" "$(_dep_pkg_version libnvsdm)" OK
        elif repo_has libnvsdm && dep_apt_install libnvsdm; then dep_record "DCGM" "pacote libnvsdm (NVSwitches)" "instalado" "$(_dep_pkg_version libnvsdm)" CORRIGIDO
        else dep_record "DCGM" "pacote libnvsdm (NVSwitches)" "instalado" "ausente: o DCGM nao monitora os NVSwitches" AVISO; fi
        IB_CAS=$(ibstat -l 2>/dev/null | wc -l | tr -d ' ')
        if [ "${IB_CAS:-0}" -gt 0 ]; then
            dep_record "Fabric Manager" "adaptadores de gerencia (ibstat -l)" "listados" "$IB_CAS adaptador(es): $(ibstat -l 2>/dev/null | tr '\n' ' ')" OK
        else
            dep_record "Fabric Manager" "adaptadores de gerencia (ibstat -l)" "listados" "nenhum adaptador listado" AVISO
        fi
    else
        NSCQ_PKG=$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'libnvidia-nscq*' 2>/dev/null | awk '$1 ~ /^(ii|hi)$/ {print $2; exit}')
        if [ -n "$NSCQ_PKG" ]; then
            dep_record "DCGM" "pacote libnvidia-nscq (NVSwitches)" "instalado" "$NSCQ_PKG $(_dep_pkg_version "$NSCQ_PKG")" OK
        else
            dep_record "DCGM" "pacote libnvidia-nscq (NVSwitches)" "instalado" "ausente: o DCGM nao monitora os NVSwitches" AVISO
        fi
    fi
    if fabric_ready; then
        dep_record "Fabric Manager" "estado do fabric nas GPUs" "Completed/Success" "Completed/Success" OK
    else
        dep_record "Fabric Manager" "estado do fabric nas GPUs" "Completed/Success" "$(fabric_states | sort | uniq -c | tr -s ' ' | tr '\n' ';')" FALTANDO
    fi
fi

# ==============================================================================
# CUDA Toolkit (versao alinhada ao driver; minimo 12.8 para Blackwell) + NCCL
# ==============================================================================
MIN_CUDA_VERSION="12.8"
# O perfil pode exigir mais (ex.: B300 = sm_103, que exige CUDA 12.9)
if [ -n "$PERFIL_CUDA_MIN" ] && dep_version_ge "$PERFIL_CUDA_MIN" "$MIN_CUDA_VERSION"; then
    MIN_CUDA_VERSION="$PERFIL_CUDA_MIN"
fi

# Retorna sucesso se a versao $1 for maior ou igual a $2
version_ge() { dep_version_ge "$@"; }

# Remove o CUDA antigo do Ubuntu (12.0, sem suporte a Blackwell) para evitar dois nvcc no sistema
if dpkg -s nvidia-cuda-toolkit &>/dev/null; then
    log "Etapa: Remocao do nvidia-cuda-toolkit do Ubuntu - Iniciado"
    if sudo DEBIAN_FRONTEND=noninteractive apt-get remove -y nvidia-cuda-toolkit &>$ERR_DIR/err_remove_cuda.log; then
        log "Etapa: Remocao do nvidia-cuda-toolkit do Ubuntu - Finalizado"
    else
        ERR=$(pkg_err $ERR_DIR/err_remove_cuda.log)
        log "Etapa: Remocao do nvidia-cuda-toolkit do Ubuntu - Erro: $ERR"
    fi
fi

# Versao maxima de CUDA suportada pelo driver (compativel com o formato antigo e o novo do driver 620+)
get_driver_cuda() {
    local v
    v=$(nvsmi -q 2>/dev/null | grep -oE "CUDA UMD Version *: *[0-9]+\.[0-9]+" | grep -oE "[0-9]+\.[0-9]+$" | head -n1)
    [ -z "$v" ] && v=$(nvsmi -q 2>/dev/null | grep -oE "CUDA Version *: *[0-9]+\.[0-9]+" | grep -oE "[0-9]+\.[0-9]+$" | head -n1)
    [ -z "$v" ] && v=$(nvsmi 2>/dev/null | grep -oE "CUDA (UMD )?Version: *[0-9]+\.[0-9]+" | grep -oE "[0-9]+\.[0-9]+$" | head -n1)
    if [ -z "$v" ] && command -v python3 &> /dev/null; then
        v=$(python3 -c 'import ctypes; l = ctypes.CDLL("libcuda.so.1"); x = ctypes.c_int(); l.cuDriverGetVersion(ctypes.byref(x)); print("%d.%d" % (x.value // 1000, (x.value % 1000) // 10))' 2>/dev/null)
    fi
    echo "$v"
}
DRIVER_CUDA=$(get_driver_cuda)
CUDA_VER=""
# Pre-requisito: o nvcc usa o g++ como compilador do host (nccl-tests e teste funcional do CUDA)
log "--- Verificacao de dependencias: CUDA Toolkit (pre-requisitos) ---"
dep_cmd "CUDA Toolkit" g++ g++ || true
if [ -n "$DRIVER_CUDA" ]; then
    dep_record "CUDA Toolkit" "CUDA suportado pelo driver" ">= $MIN_CUDA_VERSION" "$DRIVER_CUDA" "$(version_ge "$DRIVER_CUDA" "$MIN_CUDA_VERSION" && echo OK || echo FALTANDO)"
else
    dep_record "CUDA Toolkit" "CUDA suportado pelo driver" ">= $MIN_CUDA_VERSION" "nao foi possivel ler" FALTANDO
fi
log "Etapa: Instalacao do CUDA Toolkit - Iniciado (driver suporta ate CUDA ${DRIVER_CUDA:-desconhecido})"
if [ -z "$DRIVER_CUDA" ]; then
    log "Etapa: Instalacao do CUDA Toolkit - Erro: nao foi possivel ler a versao de CUDA suportada pelo driver."
elif ! version_ge "$DRIVER_CUDA" "$MIN_CUDA_VERSION"; then
    log "ALERTA CRITICO DE SOFTWARE: o driver suporta apenas CUDA $DRIVER_CUDA (minimo $MIN_CUDA_VERSION para este servidor, perfil $PERFIL_ID). Atualize o driver NVIDIA."
else
    # Maior cuda-toolkit-X-Y do repositorio que nao ultrapasse a versao suportada pelo driver
    CUDA_VER=$(apt-cache pkgnames cuda-toolkit- 2>/dev/null | grep -E "^cuda-toolkit-[0-9]+-[0-9]+$" \
        | sed -E 's/^cuda-toolkit-([0-9]+)-([0-9]+)$/\1.\2/' | sort -V \
        | while read -r v; do version_ge "$DRIVER_CUDA" "$v" && version_ge "$v" "$MIN_CUDA_VERSION" && echo "$v"; done | tail -n1)

    if [ -z "$CUDA_VER" ]; then
        log "Etapa: Instalacao do CUDA Toolkit - Erro: nenhum cuda-toolkit entre $MIN_CUDA_VERSION e $DRIVER_CUDA disponivel no repositorio."
    else
        CUDA_PKG="cuda-toolkit-${CUDA_VER/./-}"
        if dpkg -s "$CUDA_PKG" &>/dev/null; then
            log "Etapa: Instalacao do CUDA Toolkit - Finalizado ($CUDA_PKG ja instalado)"
        elif sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "$CUDA_PKG" &>$ERR_DIR/err_cuda_install.log; then
            log "Etapa: Instalacao do CUDA Toolkit - Finalizado ($CUDA_PKG instalado com sucesso)"
        else
            ERR=$(pkg_err $ERR_DIR/err_cuda_install.log)
            log "Etapa: Instalacao do CUDA Toolkit - Erro: Falha na instalacao de $CUDA_PKG: $ERR"
            CUDA_VER=""
        fi
        # Garante que /usr/local/cuda aponte para a versao escolhida
        [ -n "$CUDA_VER" ] && [ -d "/usr/local/cuda-$CUDA_VER" ] && sudo update-alternatives --set cuda "/usr/local/cuda-$CUDA_VER" &>/dev/null || true
    fi
fi

if [ -n "$CUDA_VER" ]; then
    log "Etapa: Instalacao da NCCL (build para CUDA $CUDA_VER) - Iniciado"
    NCCL_CANDIDATES=$(apt-cache madison libnccl2 2>/dev/null | awk -F'|' '{gsub(/ /, "", $2); print $2}')
    # Preferencia: build exato para a versao do CUDA; senao, o maior build do mesmo major sem ultrapassa-la
    NCCL_VER=$(echo "$NCCL_CANDIDATES" | grep -E "\+cuda${CUDA_VER}$" | sort -V | tail -n1)
    if [ -z "$NCCL_VER" ]; then
        NCCL_VER=$(echo "$NCCL_CANDIDATES" | grep -E "\+cuda${CUDA_VER%%.*}\.[0-9]+$" \
            | while read -r v; do version_ge "$CUDA_VER" "${v##*+cuda}" && echo "$v"; done | sort -V | tail -n1)
    fi
    NCCL_INSTALLED=$(dpkg-query -W -f='${Version}' libnccl2 2>/dev/null || true)

    if [ -z "$NCCL_VER" ]; then
        log "Etapa: Instalacao da NCCL - Erro: nenhuma versao de libnccl2 compativel com CUDA $CUDA_VER no repositorio."
    elif [ "$NCCL_INSTALLED" = "$NCCL_VER" ] && dpkg -s libnccl-dev &>/dev/null; then
        log "Etapa: Instalacao da NCCL - Finalizado ($NCCL_VER ja instalada)"
    elif sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades "libnccl2=$NCCL_VER" "libnccl-dev=$NCCL_VER" &>$ERR_DIR/err_nccl_install.log; then
        log "Etapa: Instalacao da NCCL - Finalizado ($NCCL_VER instalada com sucesso)"
    else
        ERR=$(pkg_err $ERR_DIR/err_nccl_install.log)
        log "Etapa: Instalacao da NCCL - Erro: Falha na instalacao de $NCCL_VER: $ERR"
    fi
fi

# ==============================================================================
# Dependencias de execucao do CUDA e da NCCL
# Teste funcional: compila um kernel minimo para a arquitetura das GPUs e o executa em cada GPU.
# A compilacao valida toolkit + g++ + suporte a arquitetura (falha = FALTANDO, bloqueia o NCCL).
# A execucao valida driver + fabric; uma falha so gera aviso, porque pode ser defeito de hardware,
# que e avaliado pelo DCGM (nao deve virar pendencia de configuracao).
# ==============================================================================
log "--- Verificacao de dependencias: CUDA Toolkit e NCCL ---"
if [ -n "$CUDA_VER" ] && [ -x /usr/local/cuda/bin/nvcc ]; then
    dep_record "CUDA Toolkit" "nvcc" "CUDA $CUDA_VER" "$(/usr/local/cuda/bin/nvcc --version 2>/dev/null | grep -oE 'release [0-9.]+')" OK
    CT_DIR=$(mktemp -d /tmp/gpu-homolog-cudatest.XXXXXX)
    cat > "$CT_DIR/teste.cu" <<'CUEOF'
#include <cstdio>
__global__ void k(int *o) { o[threadIdx.x] = threadIdx.x; }
int main() {
    int n = 0, ok = 0;
    cudaError_t e = cudaGetDeviceCount(&n);
    if (e != cudaSuccess) { printf("cudaGetDeviceCount: erro %d (%s)\n", (int)e, cudaGetErrorString(e)); return 2; }
    for (int d = 0; d < n; d++) {
        int *p = 0, h[32] = {0};
        cudaSetDevice(d);
        if ((e = cudaMalloc(&p, sizeof(h))) != cudaSuccess) { printf("GPU %d: cudaMalloc: %s\n", d, cudaGetErrorString(e)); continue; }
        k<<<1, 32>>>(p);
        e = cudaMemcpy(h, p, sizeof(h), cudaMemcpyDeviceToHost);
        cudaFree(p);
        if (e == cudaSuccess && h[31] == 31) ok++; else printf("GPU %d: %s\n", d, cudaGetErrorString(e));
    }
    printf("kernel executado em %d de %d GPU(s)\n", ok, n);
    return ok == n ? 0 : 3;
}
CUEOF
    CT_GENCODE=""
    for cc in $(nvsmi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | tr -d ' .' | sort -u); do
        [[ "$cc" =~ ^[0-9]+$ ]] && CT_GENCODE="$CT_GENCODE -gencode=arch=compute_${cc},code=sm_${cc}"
    done
    if CT_OUT=$(cd "$CT_DIR" && timeout 300 /usr/local/cuda/bin/nvcc $CT_GENCODE -o teste teste.cu 2>&1); then
        dep_record "CUDA Toolkit" "compilacao de kernel para as GPUs" "compila (${CT_GENCODE:- arquitetura padrao})" "ok" OK
        if CT_OUT=$(timeout 120 "$CT_DIR/teste" 2>&1); then
            dep_record "CUDA Toolkit" "execucao de kernel nas GPUs" "todas as GPUs" "$(echo "$CT_OUT" | tail -n1)" OK
        else
            dep_record "CUDA Toolkit" "execucao de kernel nas GPUs" "todas as GPUs" "$(echo "${CT_OUT:-sem resposta em 120s}" | tr '\n' ' ') (driver, fabric ou GPU; o hardware e avaliado pelo DCGM)" AVISO
        fi
    else
        dep_record "CUDA Toolkit" "compilacao de kernel para as GPUs" "compila (${CT_GENCODE:- arquitetura padrao})" "$(echo "$CT_OUT" | grep -iE "error|fatal" | head -n 2 | tr '\n' ' ')" FALTANDO
    fi
    rm -rf "$CT_DIR"
else
    dep_record "CUDA Toolkit" "nvcc" "instalado em /usr/local/cuda" "ausente" FALTANDO
fi
if dpkg -s libnccl2 &>/dev/null && dpkg -s libnccl-dev &>/dev/null; then
    NV2=$(dpkg-query -W -f='${Version}' libnccl2 2>/dev/null); NVD=$(dpkg-query -W -f='${Version}' libnccl-dev 2>/dev/null)
    if [ "$NV2" = "$NVD" ]; then
        dep_record "NCCL" "libnccl2 e libnccl-dev" "mesma versao" "$NV2" OK
    else
        dep_record "NCCL" "libnccl2 e libnccl-dev" "mesma versao" "libnccl2 $NV2, libnccl-dev $NVD" FALTANDO
    fi
    if ldconfig -p 2>/dev/null | grep -q "libnccl.so.2"; then
        dep_record "NCCL" "biblioteca libnccl.so.2" "visivel no ldconfig" "ok" OK
    else
        dep_record "NCCL" "biblioteca libnccl.so.2" "visivel no ldconfig" "nao encontrada" FALTANDO
    fi
else
    dep_record "NCCL" "libnccl2 e libnccl-dev" "instalados" "ausentes${CUDA_VER:+ (instalacao falhou)}${CUDA_VER:- (CUDA Toolkit ausente)}" FALTANDO
fi

# ==============================================================================
# DCGM 4 (pacote alinhado a versao principal do CUDA do driver; migra do DCGM 3.x)
# ==============================================================================
# Pre-requisitos do diagnostico (o NVVS usa a libnuma; o Modulo 2 le o resultado com o jq)
log "--- Verificacao de dependencias: DCGM (pre-requisitos) ---"
dep_pkg "DCGM" libnuma1 || true
# numactl e opcional (o NVVS depende da libnuma1): se faltar, apenas aviso
dep_cmd "DCGM" numactl numactl || dep_record "DCGM" "comando numactl" "disponivel (opcional)" "ausente: $DEP_LAST_ERR" AVISO
dep_cmd "DCGM" jq jq || true
DRIVER_CUDA_MAJOR="${DRIVER_CUDA%%.*}"
DCGM_PKG="datacenter-gpu-manager-4-cuda${DRIVER_CUDA_MAJOR}"
log "Etapa: Verificacao de instalacao do DCGM 4 ($DCGM_PKG) - Iniciado"
if [ -z "$DRIVER_CUDA_MAJOR" ]; then
    log "Etapa: Verificacao de instalacao do DCGM 4 - Erro: versao de CUDA do driver desconhecida; nao e possivel escolher o pacote."
elif dpkg -s "$DCGM_PKG" &>/dev/null; then
    log "Etapa: Verificacao de instalacao do DCGM 4 ($DCGM_PKG) - Finalizado (Ja instalado)"
else
    # Migracao: remove o DCGM 3.x conforme o procedimento oficial da NVIDIA
    if dpkg -s datacenter-gpu-manager &>/dev/null || dpkg -s datacenter-gpu-manager-config &>/dev/null; then
        log "Etapa: Migracao do DCGM 3.x para o DCGM 4 - Removendo pacotes antigos..."
        sudo systemctl stop nvidia-dcgm &>/dev/null || true
        if sudo DEBIAN_FRONTEND=noninteractive apt-get purge -y datacenter-gpu-manager datacenter-gpu-manager-config &>$ERR_DIR/err_dcgm_purge.log; then
            log "Etapa: Migracao do DCGM 3.x para o DCGM 4 - DCGM 3.x removido"
        else
            ERR=$(pkg_err $ERR_DIR/err_dcgm_purge.log)
            log "Etapa: Migracao do DCGM 3.x para o DCGM 4 - Aviso: falha ao remover o DCGM 3.x: $ERR"
        fi
    fi

    log "Etapa: Verificacao de instalacao do DCGM 4 ($DCGM_PKG) - Ausente. Iniciando instalacao oficial..."
    sudo apt-get update -y &>/dev/null || true
    if sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --install-recommends "$DCGM_PKG" &>$ERR_DIR/err_dcgm_install.log; then
        sudo systemctl enable --now nvidia-dcgm &>/dev/null || true
        log "Etapa: Verificacao de instalacao do DCGM 4 ($DCGM_PKG) - Finalizado (Instalado com sucesso)"
    else
        ERR=$(pkg_err $ERR_DIR/err_dcgm_install.log)
        log "Etapa: Verificacao de instalacao do DCGM 4 ($DCGM_PKG) - Erro: Falha na instalacao: $ERR"
    fi
fi

# Garante que o servico DCGM (nv-hostengine) esteja ativo apos reboot
if command -v dcgmi &> /dev/null; then
    log "Etapa: Inicializacao do servico DCGM (nvidia-dcgm) - Iniciado"
    if sudo dcgmi discovery -l &>/dev/null; then
        log "Etapa: Inicializacao do servico DCGM (nvidia-dcgm) - Finalizado (Ja estava ativo)"
    else
        sudo systemctl enable --now nvidia-dcgm &>/dev/null || true
        DCGM_READY=false
        for i in {1..5}; do
            if sudo dcgmi discovery -l &>/dev/null; then
                DCGM_READY=true
                break
            fi
            sleep 1
        done

        if [ "$DCGM_READY" = false ] && command -v nv-hostengine &> /dev/null; then
            # Antes de iniciar o hostengine fora do systemd: encerra processos orfaos e tenta o servico mais uma vez
            sudo pkill -x nv-hostengine &>/dev/null || true
            sleep 1
            sudo systemctl restart nvidia-dcgm &>/dev/null || true
            sleep 3
            if timeout 30 sudo dcgmi discovery -l &>/dev/null; then
                DCGM_READY=true
            else
                sudo nv-hostengine &>/dev/null &
                sleep 2
                timeout 30 sudo dcgmi discovery -l &>/dev/null && DCGM_READY=true
                [ "$DCGM_READY" = true ] && log "Etapa: Servico DCGM - Aviso: o servico nvidia-dcgm nao subiu; usando nv-hostengine iniciado fora do systemd."
            fi
        fi

        if [ "$DCGM_READY" = true ]; then
            log "Etapa: Inicializacao do servico DCGM (nvidia-dcgm) - Finalizado (Servico iniciado com sucesso)"
        else
            log "Etapa: Inicializacao do servico DCGM (nvidia-dcgm) - Aviso: Nao foi possivel conectar ao host engine."
        fi
    fi
fi

# Dependencias de execucao do DCGM
if command -v dcgmi &> /dev/null; then
    dep_record "DCGM" "comando dcgmi" "instalado" "$(dcgmi --version 2>/dev/null | grep -oE "[0-9]+\.[0-9]+\.[0-9]+" | head -n1)" OK
    dep_service "DCGM" nvidia-dcgm AVISO || true
    DCGM_DISC=$(timeout 60 sudo dcgmi discovery -l 2>&1)
    DCGM_NGPU=$(echo "$DCGM_DISC" | grep -oE "^[0-9]+ GPUs? found" | grep -oE "^[0-9]+")
    if [ "${DCGM_NGPU:-0}" -ge "$EXPECTED_GPUS" ]; then
        dep_record "DCGM" "GPUs no dcgmi discovery" ">= $EXPECTED_GPUS" "$DCGM_NGPU" OK
    else
        dep_record "DCGM" "GPUs no dcgmi discovery" ">= $EXPECTED_GPUS" "${DCGM_NGPU:-0} ($(echo "$DCGM_DISC" | tail -n1))" AVISO
    fi
    if [ "$IS_NVSWITCH" = true ]; then
        DCGM_NSW=$(echo "$DCGM_DISC" | grep -oiE "^[0-9]+ NvSwitch(es)? found" | grep -oE "^[0-9]+")
        if [ "${DCGM_NSW:-0}" -gt 0 ]; then
            dep_record "DCGM" "NVSwitches no dcgmi discovery" "> 0" "$DCGM_NSW" OK
        else
            dep_record "DCGM" "NVSwitches no dcgmi discovery" "> 0" "0 (falta NSCQ/NVSDM: o DCGM nao monitora o NVLink)" AVISO
        fi
    fi
else
    dep_record "DCGM" "comando dcgmi" "instalado" "ausente (instalacao falhou: ver log)" FALTANDO
fi

# ==============================================================================
# Docker + NVIDIA Container Toolkit (necessarios para o Modulo 5 - vLLM)
# ==============================================================================
NVIDIA_CTK_VERSION="1.20.2-1"

log "Etapa: Verificacao do Docker - Iniciado"
if ! command -v docker &> /dev/null; then
    log "Etapa: Verificacao do Docker - Ausente. Instalando pacote 'docker.io'..."
    if sudo DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io &>$ERR_DIR/err_docker_install.log; then
        log "Etapa: Verificacao do Docker - Finalizado (Instalado com sucesso)"
    else
        ERR=$(pkg_err $ERR_DIR/err_docker_install.log)
        log "Etapa: Verificacao do Docker - Erro: Falha na instalacao: $ERR"
    fi
else
    log "Etapa: Verificacao do Docker - Finalizado (Ja instalado)"
fi
if command -v docker &> /dev/null; then
    sudo systemctl enable --now docker &>/dev/null || log "Etapa: Servico Docker - Aviso: nao foi possivel ativar o servico."
fi

log "Etapa: Verificacao do NVIDIA Container Toolkit (nvidia-ctk) - Iniciado"
if ! command -v nvidia-ctk &> /dev/null; then
    log "Etapa: Verificacao do NVIDIA Container Toolkit (nvidia-ctk) - Ausente. Configurando repositorio oficial e instalando versao $NVIDIA_CTK_VERSION..."
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl gnupg2 &>/dev/null || true
    curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | sudo gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
    # So grava a lista de fontes se o download veio de fato (uma pagina de erro quebraria o apt-get update)
    CTK_LIST=$(curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list 2>>$ERR_DIR/err_ctk_install.log || true)
    if echo "$CTK_LIST" | grep -q "^deb "; then
        echo "$CTK_LIST" | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
            sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
    else
        log "Etapa: Verificacao do NVIDIA Container Toolkit (nvidia-ctk) - Erro: lista de fontes do repositorio NVIDIA nao obtida (download falhou ou conteudo invalido); repositorio nao configurado."
    fi
    sudo apt-get update -y &>/dev/null || true

    CTK_PKGS="nvidia-container-toolkit nvidia-container-toolkit-base libnvidia-container-tools libnvidia-container1"
    CTK_PINNED=""
    for p in $CTK_PKGS; do CTK_PINNED="$CTK_PINNED $p=$NVIDIA_CTK_VERSION"; done

    if sudo DEBIAN_FRONTEND=noninteractive apt-get install -y $CTK_PINNED &>$ERR_DIR/err_ctk_install.log; then
        log "Etapa: Verificacao do NVIDIA Container Toolkit (nvidia-ctk) - Finalizado (Instalada a versao $NVIDIA_CTK_VERSION)"
    elif sudo DEBIAN_FRONTEND=noninteractive apt-get install -y $CTK_PKGS &>>$ERR_DIR/err_ctk_install.log; then
        log "Etapa: Verificacao do NVIDIA Container Toolkit (nvidia-ctk) - Aviso: versao $NVIDIA_CTK_VERSION indisponivel no repositorio; instalada a versao mais recente."
    else
        ERR=$(pkg_err $ERR_DIR/err_ctk_install.log)
        log "Etapa: Verificacao do NVIDIA Container Toolkit (nvidia-ctk) - Erro: Falha na instalacao: $ERR"
    fi
else
    log "Etapa: Verificacao do NVIDIA Container Toolkit (nvidia-ctk) - Finalizado (Ja instalado)"
fi

if command -v docker &> /dev/null && command -v nvidia-ctk &> /dev/null; then
    # Configura o runtime NVIDIA no Docker apenas se ainda nao estiver registrado (evita reiniciar o Docker a toa)
    log "Etapa: Configuracao do runtime NVIDIA no Docker - Iniciado"
    # Verifica o runtime registrado (a saida completa do docker info cita "nvidia" mesmo sem o runtime configurado)
    if sudo docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q '"nvidia"'; then
        log "Etapa: Configuracao do runtime NVIDIA no Docker - Finalizado (Ja configurado)"
    elif sudo nvidia-ctk runtime configure --runtime=docker &>$ERR_DIR/err_ctk_config.log && sudo systemctl restart docker &>>$ERR_DIR/err_ctk_config.log; then
        log "Etapa: Configuracao do runtime NVIDIA no Docker - Finalizado (Configurado e Docker reiniciado)"
    else
        ERR=$(pkg_err $ERR_DIR/err_ctk_config.log)
        log "Etapa: Configuracao do runtime NVIDIA no Docker - Erro: $ERR"
    fi

    # Valida se o container enxerga todas as GPUs esperadas (requisito do Modulo 5)
    log "Etapa: Validacao de GPUs dentro do container Docker - Iniciado"
    CONTAINER_OUT=$(sudo timeout "$CONTAINER_TIMEOUT" docker run --rm --gpus all ubuntu nvidia-smi -L 2>&1 || true)
    CONTAINER_GPUS=$(echo "$CONTAINER_OUT" | grep -cE "^GPU [0-9]+:" || true)
    if [ "$CONTAINER_GPUS" -lt "$EXPECTED_GPUS" ]; then
        # Autocorrecao: reconfigura o runtime NVIDIA, reinicia o Docker e tenta mais uma vez
        log "Etapa: Validacao de GPUs dentro do container Docker - Aviso: $CONTAINER_GPUS/$EXPECTED_GPUS GPUs; reconfigurando o runtime NVIDIA e tentando novamente..."
        sudo nvidia-ctk runtime configure --runtime=docker &>>$ERR_DIR/err_ctk_config.log
        sudo systemctl restart docker &>>$ERR_DIR/err_ctk_config.log
        sleep 5
        CONTAINER_OUT=$(sudo timeout "$CONTAINER_TIMEOUT" docker run --rm --gpus all ubuntu nvidia-smi -L 2>&1 || true)
        CONTAINER_GPUS=$(echo "$CONTAINER_OUT" | grep -cE "^GPU [0-9]+:" || true)
    fi
    if [ "$CONTAINER_GPUS" -ge "$EXPECTED_GPUS" ]; then
        log "Etapa: Validacao de GPUs dentro do container Docker - Finalizado ($CONTAINER_GPUS/$EXPECTED_GPUS GPUs visiveis)"
        dep_record "Docker" "GPUs visiveis no container" ">= $EXPECTED_GPUS" "$CONTAINER_GPUS" OK
    else
        ERR=$(echo "$CONTAINER_OUT" | tr '\n' ' ' | tail -c 250)
        log "ALERTA CRITICO DE CONTAINER: apenas $CONTAINER_GPUS/$EXPECTED_GPUS GPUs visiveis dentro do Docker. O Modulo 5 (vLLM) vai falhar. Detalhe: $ERR"
        dep_record "Docker" "GPUs visiveis no container" ">= $EXPECTED_GPUS" "$CONTAINER_GPUS ($ERR)" FALTANDO
    fi
else
    log "ALERTA CRITICO DE CONTAINER: Docker ou NVIDIA Container Toolkit indisponivel. O Modulo 5 (vLLM) nao podera ser executado."
fi

# Dependencias de execucao do Docker (as GPUs no container foram verificadas acima)
log "--- Verificacao de dependencias: Docker ---"
if dep_cmd "Docker" docker -; then
    dep_service "Docker" docker || true
    if sudo docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q '"nvidia"'; then
        dep_record "Docker" "runtime nvidia registrado" "registrado" "registrado" OK
    else
        dep_record "Docker" "runtime nvidia registrado" "registrado" "ausente" FALTANDO
    fi
fi
dep_cmd "Docker" nvidia-ctk - || true

# Funcao aprimorada de coleta: captura stdout + stderr e nunca deixa "Erro: " vazio
collect_data() {
    local step_name="$1"
    local command_to_run="$2"
    local output_file="$3"

    log "Etapa: $step_name - Iniciado"
    local rc=0
    timeout "$COLLECT_TIMEOUT" bash -c "$command_to_run" > "$output_file" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        log "Etapa: $step_name - Finalizado"
    else
        ERR=$(tr '\n' ' ' < "$output_file" | sed 's/ *$//' | head -c 250)
        [ -z "$ERR" ] && ERR="Codigo de retorno diferente de zero sem mensagem."
        if [ "$rc" -eq 124 ]; then
            ERR="sem resposta em ${COLLECT_TIMEOUT}s (timeout)$( [ -s "$output_file" ] && echo ". Saida parcial: $ERR")"
        fi
        log "Etapa: $step_name - Erro: $ERR"
    fi
}

collect_data "Coleta Data" "date -Is" "$BASE_DIR/inventario/data.txt"
collect_data "Coleta NVIDIA SMI Q" "nvidia-smi -q" "$BASE_DIR/inventario/nvidia-smi-q.txt"
collect_data "Coleta Topologia NVIDIA" "nvidia-smi topo -m" "$BASE_DIR/inventario/topologia.txt"
collect_data "Coleta Lista de GPUs" "nvidia-smi -L" "$BASE_DIR/inventario/gpus.txt"
collect_data "Coleta Status PCIe" "nvidia-smi --query-gpu=index,name,pci.bus_id,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max,memory.total,power.limit --format=csv" "$BASE_DIR/inventario/pcie_status.txt"

if command -v dcgmi &> /dev/null; then
    collect_data "Coleta DCGM Discovery" "sudo dcgmi discovery -l" "$BASE_DIR/inventario/dcgm-discovery.txt"
    collect_data "Coleta DCGM Version" "dcgmi --version; dpkg -l 'datacenter-gpu-manager*' | grep '^ii'" "$BASE_DIR/inventario/dcgm-version.txt"
fi

if [ "$IS_NVSWITCH" = true ]; then
    collect_data "Coleta Fabric Manager" "nvidia-smi -q | grep -A 4 '^    Fabric'; echo; nv-fabricmanager --version; dpkg -l | grep -E 'fabricmanager|nvlsm|nvsdm|nscq|nvidia-open|nvidia-driver-pinning'; echo; systemctl status nvidia-fabricmanager --no-pager -n 20" "$BASE_DIR/inventario/fabricmanager.txt"
fi

if [ -x /usr/local/cuda/bin/nvcc ]; then
    collect_data "Coleta CUDA Version" "/usr/local/cuda/bin/nvcc --version" "$BASE_DIR/inventario/cuda-version.txt"
fi
collect_data "Coleta NCCL Version" "dpkg-query -W -f='\${Package} \${Version}\n' libnccl2 libnccl-dev" "$BASE_DIR/inventario/nccl-version.txt"

if command -v docker &> /dev/null; then
    collect_data "Coleta Docker / NVIDIA Container Toolkit Version" "docker --version; nvidia-ctk --version" "$BASE_DIR/inventario/docker-version.txt"
fi

collect_data "Coleta Kernel Info" "uname -a" "$BASE_DIR/inventario/kernel.txt"
collect_data "Coleta Kernel Cmdline" "cat /proc/cmdline" "$BASE_DIR/inventario/cmdline.txt"
collect_data "Coleta CPU Info" "lscpu" "$BASE_DIR/inventario/lscpu.txt"
collect_data "Coleta Memoria RAM" "free -h" "$BASE_DIR/inventario/free.txt"
collect_data "Coleta Discos" "lsblk" "$BASE_DIR/inventario/lsblk.txt"
collect_data "Coleta Dispositivos PCI" "lspci -nn" "$BASE_DIR/inventario/lspci.txt"

if command -v ipmitool &> /dev/null; then
    collect_data "Coleta IPMI SEL (Logs BMC)" "sudo ipmitool sel elist" "$BASE_DIR/inventario/ipmi_sel.txt"
fi

# ==============================================================================
# Validacao do link PCIe de cada GPU (largura atual e geracao maxima do link)
# A geracao ATUAL cai com a GPU ociosa (economia de energia), por isso valida-se
# a geracao MAXIMA do link; a geracao sob carga e verificada na telemetria.
# A geracao esperada e o maximo suportado pela propria GPU (ex.: L40S = Gen4,
# RTX PRO 6000 Blackwell = Gen5): reprova quando a plataforma limita a GPU.
# EXPECTED_PCIE_GEN so e usado se o driver nao informar o maximo da GPU.
# ==============================================================================
EXPECTED_PCIE_GEN=5
EXPECTED_PCIE_WIDTH=16
PCIE_FAIL=0
PCIE_PERFIL_DIV=""

PCIE_FIELDS="index,pci.bus_id,pcie.link.gen.max,pcie.link.width.current,pcie.link.gen.gpumax"
nvsmi --query-gpu=pcie.link.gen.gpumax --format=csv,noheader &> /dev/null || PCIE_FIELDS="index,pci.bus_id,pcie.link.gen.max,pcie.link.width.current"

log "--- Validacao do Link PCIe (esperado: geracao maxima suportada pela GPU, x$EXPECTED_PCIE_WIDTH) ---"
while IFS=', ' read -r idx bus gen_max width_cur gpu_gen_max; do
    exp_gen="$EXPECTED_PCIE_GEN"
    [[ "$PERFIL_PCIE_GEN" =~ ^[0-9]+$ ]] && exp_gen="$PERFIL_PCIE_GEN"
    if [[ "$gpu_gen_max" =~ ^[0-9]+$ ]]; then
        # A geracao maxima informada pela propria GPU prevalece; divergencia do perfil vira aviso
        [[ "$PERFIL_PCIE_GEN" =~ ^[0-9]+$ ]] && [ "$gpu_gen_max" != "$PERFIL_PCIE_GEN" ] && PCIE_PERFIL_DIV="$PCIE_PERFIL_DIV GPU $idx (Gen$gpu_gen_max)"
        exp_gen="$gpu_gen_max"
    fi
    if ! [[ "$gen_max" =~ ^[0-9]+$ && "$width_cur" =~ ^[0-9]+$ ]]; then
        log "GPU $idx ($bus): ERRO - nao foi possivel ler o link PCIe (gen_max=$gen_max, width=$width_cur)"
        PCIE_FAIL=$((PCIE_FAIL + 1))
    elif [ "$width_cur" -lt "$EXPECTED_PCIE_WIDTH" ] || [ "$gen_max" -lt "$exp_gen" ]; then
        log "GPU $idx ($bus): FALHA - link Gen$gen_max x$width_cur (esperado Gen$exp_gen x$EXPECTED_PCIE_WIDTH)"
        PCIE_FAIL=$((PCIE_FAIL + 1))
    else
        log "GPU $idx ($bus): OK - Gen$gen_max x$width_cur (maximo da GPU: Gen$exp_gen)"
    fi
done < <(nvsmi --query-gpu="$PCIE_FIELDS" --format=csv,noheader,nounits 2>/dev/null)

[ -n "$PCIE_PERFIL_DIV" ] && log "AVISO DE PERFIL: GPU(s) informam geracao PCIe maxima diferente da prevista no perfil $PERFIL_ID (Gen$PERFIL_PCIE_GEN):$PCIE_PERFIL_DIV."

# ==============================================================================
# Requisitos do perfil: NVLink, MIG e limite de potencia
# ==============================================================================
if command -v nvidia-smi &> /dev/null && nvsmi -L &> /dev/null; then
    # NVLink: links ativos por GPU (nvidia-smi nvlink -s)
    if [ "$PERFIL_NVLINK" = "nvswitch" ] || [ "$PERFIL_NVLINK" = "ponte-opcional" ] || [ "$IS_NVSWITCH" = true ]; then
        log "--- Verificacao do NVLink (perfil: ${PERFIL_NVLINK:-nao informado}) ---"
        nvsmi nvlink -s > "$BASE_DIR/inventario/nvlink.txt" 2>&1
        # "GPU ativos inativos" por GPU
        NVL_TABLE=$(awk '/^GPU [0-9]+:/ { g = $2; sub(/:$/, "", g); a[g] += 0; i[g] += 0; next }
            g != "" && /Link [0-9]+:/ { if ($0 ~ /[Ii]nactive|N\/A/) i[g]++; else if ($0 ~ /GB\/s/) a[g]++ }
            END { for (k in a) print k, a[k], i[k] }' "$BASE_DIR/inventario/nvlink.txt" | sort -n)
        NVL_MIN=$(echo "$NVL_TABLE" | awk 'NF { if (m == "" || $2 < m) m = $2 } END { print m + 0 }')
        NVL_MAX=$(echo "$NVL_TABLE" | awk 'NF { if ($2 > m) m = $2 } END { print m + 0 }')
        NVL_DESC=$(echo "$NVL_TABLE" | awk 'NF { printf "%sGPU %s: %s ativo(s)%s", (n++ ? "; " : ""), $1, $2, ($3 > 0 ? ", " $3 " inativo(s)" : "") }')
        if [ "$PERFIL_NVLINK" = "nvswitch" ] || [ "$IS_NVSWITCH" = true ]; then
            if [ -z "$NVL_TABLE" ]; then
                log "ALERTA NVLINK: nao foi possivel ler os links NVLink (nvidia-smi nvlink -s); ver inventario/nvlink.txt."
            elif [ "$NVL_MIN" -eq 0 ] || [ "$NVL_MIN" -ne "$NVL_MAX" ]; then
                log "ALERTA NVLINK: links NVLink ativos diferentes entre as GPUs ou GPU sem NVLink ($NVL_DESC)."
            else
                log "NVLink: OK - $NVL_MAX link(s) ativo(s) em cada GPU."
            fi
        elif [ "$NVL_MAX" -eq 0 ]; then
            log "NVLink: nenhuma ponte NVLink instalada (opcional neste modelo)."
        elif [ "$NVL_MIN" -eq 0 ] || [ "$NVL_MIN" -ne "$NVL_MAX" ]; then
            log "AVISO DE PERFIL: pontes NVLink em apenas parte das GPUs ou com links inativos ($NVL_DESC)."
        else
            log "NVLink: pontes instaladas - $NVL_MAX link(s) ativo(s) em cada GPU."
        fi
    fi

    # MIG: precisa estar desligado (o MIG divide a GPU e limita DCGM, NCCL e vLLM)
    MIG_ON=$(nvsmi --query-gpu=index,mig.mode.current --format=csv,noheader 2>/dev/null | awk -F', *' '$2 == "Enabled" {print $1}' | tr '\n' ' ' | sed 's/ $//')
    if [ -n "$MIG_ON" ]; then
        log "Etapa: MIG - habilitado nas GPUs $MIG_ON; desativando..."
        run_bounded "$NVSMI_TIMEOUT" sudo nvidia-smi -mig 0 &>$ERR_DIR/err_mig.log || true
        MIG_ON=$(nvsmi --query-gpu=index,mig.mode.current --format=csv,noheader 2>/dev/null | awk -F', *' '$2 == "Enabled" {print $1}' | tr '\n' ' ' | sed 's/ $//')
        if [ -n "$MIG_ON" ]; then
            # No Hopper/Blackwell a mudanca so vale apos reset da GPU (servidor dedicado: reset permitido)
            for g in $MIG_ON; do run_bounded 120 sudo nvidia-smi -r -i "$g" &>>$ERR_DIR/err_mig.log || true; done
        fi
        MIG_ON=$(nvsmi --query-gpu=index,mig.mode.current --format=csv,noheader 2>/dev/null | awk -F', *' '$2 == "Enabled" {print $1}' | tr '\n' ' ' | sed 's/ $//')
        if [ -n "$MIG_ON" ]; then
            log "ALERTA CRITICO DE SOFTWARE: MIG continua habilitado nas GPUs $MIG_ON (a desativacao pode exigir reset da GPU ou reboot: $(tr '\n' ' ' < $ERR_DIR/err_mig.log | head -c 200))."
            dep_record "Perfil da GPU" "MIG desligado" "Disabled" "Enabled nas GPUs $MIG_ON" FALTANDO
        else
            dep_record "Perfil da GPU" "MIG desligado" "Disabled" "desativado agora" CORRIGIDO
        fi
    else
        dep_record "Perfil da GPU" "MIG desligado" "Disabled" "desligado ou nao suportado" OK
    fi

    # Potencia: limite atual abaixo do padrao da GPU = power capping (reduz desempenho)
    PWR_CAP=$(nvsmi --query-gpu=index,power.limit,power.default_limit --format=csv,noheader,nounits 2>/dev/null \
        | awk -F', *' '$2 ~ /^[0-9.]+$/ && $3 ~ /^[0-9.]+$/ && $2 + 1 < $3 { printf "%sGPU %s: %.0f W (padrao %.0f W)", (n++ ? "; " : ""), $1, $2, $3 }')
    PWR_DEF=$(nvsmi --query-gpu=power.default_limit --format=csv,noheader,nounits 2>/dev/null | sort -u | tr '\n' ' ' | sed 's/ $//')
    log "Potencia: limite padrao ${PWR_DEF:-?} W por GPU (nominal do perfil: ${PERFIL_POTENCIA_W:-?} W)."
    [ -n "$PWR_CAP" ] && log "AVISO DE PLATAFORMA: limite de potencia abaixo do padrao da GPU (power capping): $PWR_CAP."
    MEM_TOT=$(nvsmi --query-gpu=memory.total --format=csv,noheader 2>/dev/null | sort -u | tr '\n' ' ' | sed 's/ $//')
    log "Memoria por GPU: ${MEM_TOT:-?} (nominal do perfil: ${PERFIL_MEM_GB:-?} GB; a memoria utilizavel e menor que a nominal)."
fi

# ==============================================================================
# Verificacao do IOMMU: em servidores bare-metal, o IOMMU em modo de traducao pode
# fazer o P2P entre GPUs falhar ou corromper dados (teste pcie do DCGM)
# ==============================================================================
log "--- Verificacao do IOMMU (P2P entre GPUs) ---"
IOMMU_MODE="desligado"
if [ -n "$(ls -A /sys/kernel/iommu_groups 2>/dev/null)" ]; then
    GPU_BDF=$(nvsmi --query-gpu=pci.bus_id --format=csv,noheader 2>/dev/null | head -n1 | tr 'A-F' 'a-f')
    GPU_BDF="${GPU_BDF: -12}"
    IOMMU_TYPE=$(cat "/sys/bus/pci/devices/$GPU_BDF/iommu_group/type" 2>/dev/null)
    case "$IOMMU_TYPE" in
        identity) IOMMU_MODE="passthrough" ;;
        DMA*)     IOMMU_MODE="traducao ($IOMMU_TYPE)" ;;
        *)        IOMMU_MODE="ligado (tipo: ${IOMMU_TYPE:-desconhecido})" ;;
    esac
fi
log "IOMMU: $IOMMU_MODE | Kernel cmdline: $(cat /proc/cmdline 2>/dev/null)"
if [[ "$IOMMU_MODE" == traducao* ]]; then
    if [ "$IS_NVSWITCH" = true ]; then
        log "AVISO DE PLATAFORMA: IOMMU em modo de traducao. Neste servidor o P2P entre GPUs passa pelo NVLink (nao e afetado), mas o GPUDirect RDMA entre GPUs e placas de rede pode perder desempenho ou falhar. Recomendacao: adicionar iommu=pt ao GRUB_CMDLINE_LINUX e reiniciar."
    else
        log "AVISO DE PLATAFORMA: IOMMU em modo de traducao. Em servidores bare-metal, o P2P entre GPUs pode falhar ou corromper dados. Recomendacao: adicionar iommu=pt ao GRUB_CMDLINE_LINUX e reiniciar, ou desligar o IOMMU na BIOS se o servidor nao usa virtualizacao com passthrough."
    fi
fi

# ==============================================================================
# Auditoria de Integridade Pos-Coleta (Alerta imediato de GPU caida/Reboot)
# ==============================================================================
log "--- Auditoria de Integridade do Hardware ---"
PCI_GPUS=$(lspci -d 10de: -nn 2>/dev/null | grep -cE "\[(0300|0302)\]" || true)
SMI_GPUS=$(grep -cE "^GPU [0-9]+:" "$BASE_DIR/inventario/gpus.txt" 2>/dev/null || true)
RECOVERY_NEEDED=$(grep "GPU Recovery Action" "$BASE_DIR/inventario/nvidia-smi-q.txt" 2>/dev/null | grep -v "None" || true)

log "GPUs esperadas: $EXPECTED_GPUS | GPUs no barramento PCIe (lspci): $PCI_GPUS | GPUs saudaveis no driver: $SMI_GPUS"

# Todos os problemas sao listados (nao so o primeiro): o relatorio completo serve de base para RMA
HW_ALERTS=0
if [ "$PCI_GPUS" -lt "$EXPECTED_GPUS" ]; then
    HW_ALERTS=$((HW_ALERTS + 1))
    log "ALERTA CRITICO DE HARDWARE: Esperadas $EXPECTED_GPUS GPUs, mas apenas $PCI_GPUS aparecem no barramento PCIe!"
    log "RECOMENDACAO: GPU ausente do barramento. Verifique encaixe/riser, cabos de energia e configuracao PCIe na BIOS. Um reboot pode nao resolver."
fi
if [ "$SMI_GPUS" -lt "$PCI_GPUS" ] || grep -qiE "Unknown Error|Unable to determine" "$BASE_DIR/inventario/gpus.txt" 2>/dev/null; then
    HW_ALERTS=$((HW_ALERTS + 1))
    log "ALERTA CRITICO DE HARDWARE: Nem todas as GPUs estao acessiveis pelo driver ($SMI_GPUS de $PCI_GPUS no barramento)! Verifique $BASE_DIR/inventario/gpus.txt"
    log "RECOMENDACAO: Execute um REBOOT FISICO no servidor antes de iniciar qualquer teste."
fi
if [ -n "$RECOVERY_NEEDED" ]; then
    HW_ALERTS=$((HW_ALERTS + 1))
    log "ALERTA CRITICO DE DRIVER: Uma ou mais GPUs exigem reinicializacao (GPU Recovery Action != None)."
    log "RECOMENDACAO: Execute um REBOOT FISICO no servidor antes de iniciar qualquer teste."
fi
if [ "$PCIE_FAIL" -gt 0 ]; then
    HW_ALERTS=$((HW_ALERTS + 1))
    log "ALERTA CRITICO DE PCIe: $PCIE_FAIL GPU(s) com link degradado. Verifique encaixe/riser, slot e configuracao PCIe na BIOS."
fi
if [ "$HW_ALERTS" -eq 0 ]; then
    log "STATUS DO HARDWARE: SAUDAVEL ($SMI_GPUS/$EXPECTED_GPUS GPUs operacionais e sem pendencia de reboot)."
else
    log "STATUS DO HARDWARE: $HW_ALERTS problema(s) encontrado(s) (detalhes acima)."
fi

log "--- Script de Inventario Concluido ---"
