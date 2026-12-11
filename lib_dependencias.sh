#!/bin/bash
# Biblioteca compartilhada: verificacao de dependencias (v1)
# Usada pelos modulos 00 a 05 com "source". Nao e executada diretamente.
#
# Cada componente instalado pela homologacao e verificado em tres fases:
#   1. pre-requisitos antes de instalar (pacotes, headers, compilador, rede, espaco em disco)
#   2. instalacao (feita pelo proprio modulo)
#   3. dependencias de execucao (bibliotecas, servicos, modulos do kernel) e teste funcional minimo
#
# Cada verificacao vira uma linha em $BASE_DIR/inventario/dependencias.txt:
#   componente | dependencia | esperado | encontrado | status
# Status:
#   OK        - presente
#   CORRIGIDO - faltava e foi instalado/carregado automaticamente
#   FALTANDO  - nao foi possivel resolver: a etapa que depende dela fica NAO EXECUTADO
#   AVISO     - nao bloqueia (rede, teste funcional, recurso opcional); registrado para diagnostico
# A chave e "componente | dependencia": uma nova verificacao substitui a anterior.
#
# Todas as funcoes retornam 0 quando a dependencia esta disponivel ao final e 1 caso contrario.
# Sao seguras com "set -e" quando chamadas em condicao (if, ||, &&).

[ -n "${_GPU_HOMOLOG_DEP_LIB:-}" ] && return 0
_GPU_HOMOLOG_DEP_LIB=1

DEP_LIB_VERSION=1
DEP_URL_TIMEOUT="${DEP_URL_TIMEOUT:-15}"           # segundos por teste de acesso a um endereco
DEP_MODULES_CONF="${DEP_MODULES_CONF:-/etc/modules-load.d/gpu-homolog.conf}"
DEP_SYSMODULE="${DEP_SYSMODULE:-/sys/module}"            # modulos carregados (variavel apenas para testes)
DEP_LAST_ERR=""

# sudo so quando nao for root
if [ "${EUID:-$(id -u)}" -eq 0 ]; then _DEP_SUDO=""; else _DEP_SUDO="sudo"; fi

dep_file() { echo "${DEP_FILE:-${BASE_DIR:-$HOME/homologacao}/inventario/dependencias.txt}"; }

_dep_log() {
    if declare -F log >/dev/null; then log "$1"; else echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1"; fi
}
# Remove o separador de colunas e quebras de linha de um valor
_dep_clean() {
    local v
    v=$(printf '%s' "$1" | tr '\n|' ' /' | tr -s ' ')
    v="${v# }"; v="${v% }"
    printf '%s' "${v:0:300}"
}

# Cria um arquivo novo (inicio de uma homologacao: Modulo 1)
dep_reset() {
    local f; f=$(dep_file)
    mkdir -p "$(dirname "$f")" 2>/dev/null || true
    {
        echo "# Dependencias verificadas pelo GPU-Homolog (lib v$DEP_LIB_VERSION) - $(hostname) - $(date '+%Y-%m-%d %H:%M:%S')"
        echo "# componente | dependencia | esperado | encontrado | status"
    } > "$f" 2>/dev/null || true
    return 0
}

# dep_record <componente> <dependencia> <esperado> <encontrado> <status>
dep_record() {
    local comp dep exp found st f key tmp
    comp=$(_dep_clean "$1"); dep=$(_dep_clean "$2"); exp=$(_dep_clean "$3"); found=$(_dep_clean "$4"); st="$5"
    f=$(dep_file)
    [ -f "$f" ] || dep_reset
    key="$comp | $dep | "
    tmp="$f.tmp.$$"
    if awk -v k="$key" 'index($0, k) != 1' "$f" > "$tmp" 2>/dev/null; then
        cat "$tmp" > "$f" 2>/dev/null || true
    fi
    rm -f "$tmp" 2>/dev/null || true
    echo "$comp | $dep | $exp | $found | $st" >> "$f" 2>/dev/null || true
    case "$st" in
        OK)        _dep_log "Dependencia OK: $comp - $dep ($found)" ;;
        CORRIGIDO) _dep_log "Dependencia corrigida: $comp - $dep (esperado: $exp; agora: $found)" ;;
        FALTANDO)  _dep_log "DEPENDENCIA FALTANDO: $comp - $dep (esperado: $exp; encontrado: $found)" ;;
        *)         _dep_log "Dependencia com aviso: $comp - $dep (esperado: $exp; encontrado: $found)" ;;
    esac
    return 0
}

# Itens FALTANDO dos componentes que casam com a regex $1 (ex.: "CUDA Toolkit|NCCL"), em uma linha
dep_faltando() {
    local f; f=$(dep_file)
    [ -f "$f" ] || return 0
    awk -F' \\| ' -v re="^($1)$" '!/^#/ && $5 == "FALTANDO" && $1 ~ re {
        printf "%s%s - %s (esperado: %s; encontrado: %s)", (n++ ? "; " : ""), $1, $2, $3, $4 } END { if (n) print "" }' "$f"
}

# ------------------------------------------------------------------------------
# Instalacao via apt (com uma nova tentativa apos apt-get update)
# ------------------------------------------------------------------------------
dep_apt_install() {
    local logf="${DEP_LOG_DIR:-/tmp}/gpu-homolog-apt-$(echo "$*" | tr -c 'A-Za-z0-9.+-' '_' | head -c 60).log"
    if $_DEP_SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" > "$logf" 2>&1; then
        DEP_LAST_ERR=""; return 0
    fi
    $_DEP_SUDO apt-get update -y >> "$logf" 2>&1 || true
    if $_DEP_SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" >> "$logf" 2>&1; then
        DEP_LAST_ERR=""; return 0
    fi
    if [ "${PKG_BROKEN:-false}" = true ]; then
        DEP_LAST_ERR="sistema de pacotes quebrado (ver AVISO DE SOFTWARE no inicio do log)"
    else
        DEP_LAST_ERR=$(grep -iE "^E:|unable to locate|has no installation candidate|error|failed" "$logf" 2>/dev/null | awk '!v[$0]++' | head -n 2 | tr '\n' ' ' | head -c 250)
        [ -z "$DEP_LAST_ERR" ] && DEP_LAST_ERR="apt-get falhou (ver $logf)"
    fi
    return 1
}

_dep_pkg_installed() { dpkg-query -W -f='${db:Status-Abbrev}' "$1" 2>/dev/null | grep -qE '^(ii|hi)'; }
_dep_pkg_version() { dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true; }

# dep_pkg <componente> <pacote> [nao-instalar]: pacote instalado; instala se faltar
dep_pkg() {
    local comp="$1" pkg="$2" noinst="${3:-}"
    if _dep_pkg_installed "$pkg"; then
        dep_record "$comp" "pacote $pkg" "instalado" "$(_dep_pkg_version "$pkg")" OK; return 0
    fi
    if [ -n "$noinst" ]; then
        dep_record "$comp" "pacote $pkg" "instalado" "ausente" FALTANDO; return 1
    fi
    if dep_apt_install "$pkg"; then
        if _dep_pkg_installed "$pkg"; then
            dep_record "$comp" "pacote $pkg" "instalado" "$(_dep_pkg_version "$pkg")" CORRIGIDO; return 0
        fi
        DEP_LAST_ERR="apt-get concluiu, mas o pacote nao ficou instalado"
    fi
    dep_record "$comp" "pacote $pkg" "instalado" "ausente: $DEP_LAST_ERR" FALTANDO
    return 1
}

# dep_cmd <componente> <comando> <pacote|-> : comando disponivel; instala o pacote se faltar
dep_cmd() {
    local comp="$1" cmd="$2" pkg="${3:--}"
    if command -v "$cmd" >/dev/null 2>&1; then
        dep_record "$comp" "comando $cmd" "disponivel" "$(command -v "$cmd")" OK; return 0
    fi
    if [ "$pkg" = "-" ]; then
        dep_record "$comp" "comando $cmd" "disponivel" "ausente" FALTANDO; return 1
    fi
    if dep_apt_install "$pkg"; then
        if command -v "$cmd" >/dev/null 2>&1; then
            dep_record "$comp" "comando $cmd" "disponivel (pacote $pkg)" "$(command -v "$cmd")" CORRIGIDO; return 0
        fi
        DEP_LAST_ERR="pacote $pkg instalado, mas o comando nao foi encontrado"
    fi
    dep_record "$comp" "comando $cmd" "disponivel (pacote $pkg)" "ausente: $DEP_LAST_ERR" FALTANDO
    return 1
}

# dep_kmod <componente> <modulo> [AVISO]: modulo do kernel carregado; carrega e persiste no boot se faltar.
# Com "AVISO", a falha nao bloqueia (status AVISO em vez de FALTANDO).
dep_kmod() {
    local comp="$1" mod="$2" soft="${3:-}" st=FALTANDO err
    [ "$soft" = "AVISO" ] && st=AVISO
    if [ -d "$DEP_SYSMODULE/$mod" ]; then
        dep_record "$comp" "modulo do kernel $mod" "carregado" "carregado" OK; return 0
    fi
    if err=$($_DEP_SUDO modprobe "$mod" 2>&1) && [ -d "$DEP_SYSMODULE/$mod" ]; then
        if ! grep -qxF "$mod" "$DEP_MODULES_CONF" 2>/dev/null; then
            echo "$mod" | $_DEP_SUDO tee -a "$DEP_MODULES_CONF" >/dev/null 2>&1 || true
        fi
        dep_record "$comp" "modulo do kernel $mod" "carregado" "carregado agora (persistido em $DEP_MODULES_CONF)" CORRIGIDO; return 0
    fi
    dep_record "$comp" "modulo do kernel $mod" "carregado" "nao carregou: ${err:-modprobe falhou}" "$st"
    return 1
}

# dep_service <componente> <unidade> [AVISO]: servico systemd ativo; ativa se estiver parado
dep_service() {
    local comp="$1" unit="$2" soft="${3:-}" st=FALTANDO state
    [ "$soft" = "AVISO" ] && st=AVISO
    if systemctl is-active --quiet "$unit" 2>/dev/null; then
        dep_record "$comp" "servico $unit" "ativo" "ativo" OK; return 0
    fi
    $_DEP_SUDO systemctl enable --now "$unit" >/dev/null 2>&1 || true
    sleep 2
    if systemctl is-active --quiet "$unit" 2>/dev/null; then
        dep_record "$comp" "servico $unit" "ativo" "ativado agora" CORRIGIDO; return 0
    fi
    state=$(systemctl is-active "$unit" 2>/dev/null || true)
    dep_record "$comp" "servico $unit" "ativo" "${state:-inexistente}" "$st"
    return 1
}

# dep_url <componente> <nome> <url>: endereco acessivel (qualquer resposta HTTP). Falha = AVISO.
# Um proxy pode bloquear o teste e liberar o uso real; a falha definitiva aparece na etapa que usa o endereco.
dep_url() {
    local comp="$1" name="$2" url="$3" code
    code=$(curl -s -o /dev/null -w '%{http_code}' -I -L --max-time "$DEP_URL_TIMEOUT" "$url" 2>/dev/null || true)
    if [ -n "$code" ] && [ "$code" != "000" ]; then
        dep_record "$comp" "acesso a $name" "acessivel" "HTTP $code" OK; return 0
    fi
    dep_record "$comp" "acesso a $name" "acessivel" "sem resposta HTTP (limite de ${DEP_URL_TIMEOUT}s; $url)" AVISO
    return 1
}

# Espaco livre (GB inteiros) no sistema de arquivos de um caminho (ou do diretorio existente mais proximo)
dep_free_gb() {
    local p="$1"
    while [ -n "$p" ] && [ ! -e "$p" ]; do p=$(dirname "$p"); done
    df -BG --output=avail "${p:-/}" 2>/dev/null | tail -n1 | tr -dc '0-9'
}
# dep_disk <componente> <rotulo> <caminho> <GB necessarios> [AVISO]
dep_disk() {
    local comp="$1" label="$2" path="$3" need="$4" soft="${5:-}" st=FALTANDO free
    [ "$soft" = "AVISO" ] && st=AVISO
    free=$(dep_free_gb "$path")
    if [ -z "$free" ]; then
        dep_record "$comp" "espaco em disco: $label" ">= ${need} GB livres em $path" "nao foi possivel medir" AVISO; return 0
    fi
    if [ "$free" -ge "$need" ]; then
        dep_record "$comp" "espaco em disco: $label" ">= ${need} GB livres em $path" "${free} GB livres" OK; return 0
    fi
    dep_record "$comp" "espaco em disco: $label" ">= ${need} GB livres em $path" "${free} GB livres" "$st"
    return 1
}

# dep_ldd <componente> <binario>: todas as bibliotecas do binario encontradas
dep_ldd() {
    local comp="$1" bin="$2" miss
    if [ ! -x "$bin" ]; then
        dep_record "$comp" "bibliotecas de $(basename "$bin")" "todas encontradas" "binario ausente ($bin)" FALTANDO; return 1
    fi
    miss=$(ldd "$bin" 2>/dev/null | awk '/not found/ {print $1}' | tr '\n' ' ' || true)
    if [ -z "$miss" ]; then
        dep_record "$comp" "bibliotecas de $(basename "$bin")" "todas encontradas" "ok" OK; return 0
    fi
    dep_record "$comp" "bibliotecas de $(basename "$bin")" "todas encontradas" "nao encontradas: $miss" FALTANDO
    return 1
}

# run_bounded <segundos> <comando...>: executa com prazo e PARA DE ESPERAR ao fim dele.
# Diferente do "timeout", funciona mesmo quando o processo fica preso dentro do driver (estado D, imune
# ao SIGKILL), o que acontece com o nvidia-smi quando uma GPU cai: o processo preso e abandonado.
# Saida e codigo de retorno iguais aos do comando; 124 quando o prazo estoura.
run_bounded() {
    local secs="$1" d pid t=0 rc
    shift
    d=$(mktemp -d 2>/dev/null) || { timeout "$secs" "$@"; return $?; }
    ( "$@" > "$d/out" 2> "$d/err"; echo $? > "$d/rc" ) 2>/dev/null &
    pid=$!
    while [ ! -s "$d/rc" ]; do
        if [ "$t" -ge $((secs * 5)) ]; then
            pkill -9 -P "$pid" 2>/dev/null; kill -9 "$pid" 2>/dev/null
            cat "$d/out" 2>/dev/null; cat "$d/err" >&2 2>/dev/null
            rm -rf "$d"
            return 124
        fi
        sleep 0.2; t=$((t + 1))
    done
    wait "$pid" 2>/dev/null
    cat "$d/out"; cat "$d/err" >&2
    rc=$(cat "$d/rc"); rm -rf "$d"
    return "${rc:-1}"
}

# dep_check <componente> <dependencia> <esperado> <status-se-falhar> <comando...>
# Verificacao generica: executa o comando; sucesso = OK, a saida (1a linha) vai para "encontrado".
dep_check() {
    local comp="$1" dep="$2" exp="$3" st="$4" out
    shift 4
    if out=$("$@" 2>&1); then
        dep_record "$comp" "$dep" "$exp" "$(echo "${out:-ok}" | head -n1)" OK; return 0
    fi
    dep_record "$comp" "$dep" "$exp" "$(echo "${out:-falhou sem mensagem}" | tail -n1)" "$st"
    return 1
}

# Resumo para o relatorio: contagem por status e os itens que nao estao OK
dep_summary() {
    local f; f=$(dep_file)
    if [ ! -f "$f" ]; then echo "  (registro de dependencias nao encontrado: $f)"; return 0; fi
    awk -F' \\| ' '!/^#/ && NF >= 5 { c[$5]++; t++ }
        END { printf "  %d verificacoes: %d OK, %d corrigida(s) automaticamente, %d com aviso, %d faltando\n", t, c["OK"], c["CORRIGIDO"], c["AVISO"], c["FALTANDO"] }' "$f"
    for st in FALTANDO CORRIGIDO AVISO; do
        awk -F' \\| ' -v s="$st" '!/^#/ && $5 == s { printf "  [%-9s] %s - %s (esperado: %s; encontrado: %s)\n", s, $1, $2, $3, $4 }' "$f"
    done
    echo "  Lista completa: $f"
}

# ==============================================================================
# Perfis de GPU (perfis_gpu.conf)
# Identificacao: antes do driver pelo ID PCI (lspci); depois do driver pelo nome (nvidia-smi), que tem
# prioridade. O hardware detectado vale mais que o perfil: divergencias viram aviso, nao correcao silenciosa.
# Resultado em variaveis PERFIL_* e em $BASE_DIR/inventario/perfil_gpu.txt.
# ==============================================================================
PERFIS_CONF="${PERFIS_CONF:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/perfis_gpu.conf}"
_PERFIL_CAMPOS="PERFIL_ID PERFIL_DESC PERFIL_NOME_RE PERFIL_PCI_IDS PERFIL_PCI_STATUS PERFIL_CC PERFIL_CUDA_MIN PERFIL_DRIVER_MIN PERFIL_NVSWITCH PERFIL_FM_PACOTES PERFIL_NVLINK PERFIL_PCIE_GEN PERFIL_MEM_GB PERFIL_POTENCIA_W PERFIL_MIG PERFIL_DCGM_BENIGNOS"

# Retorna sucesso se a versao $1 for maior ou igual a $2
dep_version_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }

perfil_file() { echo "${BASE_DIR:-$HOME/homologacao}/inventario/perfil_gpu.txt"; }

_perfil_limpar() {
    local v
    for v in $_PERFIL_CAMPOS PERFIL_ORIGEM PERFIL_PCI_ENCONTRADO PERFIL_NOME_ENCONTRADO PERFIL_ALERTA PERFIL_AVISO; do printf -v "$v" '%s' ""; done
    PERFIL_ID="generico"; PERFIL_DESC="sem perfil cadastrado (comportamento generico)"
}
# Carrega uma linha do arquivo de perfis nas variaveis PERFIL_*
_perfil_set() {
    local v i=0 vals
    IFS='|' read -r -a vals <<< "$1"
    for v in $_PERFIL_CAMPOS; do
        printf -v "$v" '%s' "$(echo "${vals[$i]:-}" | sed 's/^ *//; s/ *$//')"
        i=$((i + 1))
    done
    [ "$PERFIL_DCGM_BENIGNOS" = "-" ] && PERFIL_DCGM_BENIGNOS=""
    [ "$PERFIL_FM_PACOTES" = "-" ] && PERFIL_FM_PACOTES=""
    return 0
}
_perfil_linhas() { grep -vE '^[[:space:]]*(#|$)' "$PERFIS_CONF" 2>/dev/null || true; }
# Linha do perfil cujo ID PCI e $1 (minusculo, 4 digitos)
_perfil_por_pci() {
    _perfil_linhas | awk -F'|' -v id="$1" '{ n = split(tolower($4), a, / +/); for (i = 1; i <= n; i++) if (a[i] == id) { print; exit } }'
}
# Linha do perfil cujo regex de nome casa com $1
_perfil_por_nome() {
    local l re
    while IFS= read -r l; do
        re=$(echo "$l" | cut -d'|' -f3)
        if [ -n "$re" ] && printf '%s\n' "$1" | grep -qE "$re"; then echo "$l"; return 0; fi
    done < <(_perfil_linhas)
    return 0
}

# Detecta o perfil das GPUs instaladas. Retorna 0 sempre; PERFIL_ID = <perfil> | generico | misto.
perfil_detectar() {
    local pcis nomes n_pci n_nome l_pci="" l_nome="" id_pci_nome=""
    _perfil_limpar
    if [ ! -f "$PERFIS_CONF" ]; then
        PERFIL_AVISO="arquivo de perfis nao encontrado ($PERFIS_CONF)"; return 0
    fi
    pcis=$(lspci -nn -d 10de: 2>/dev/null | grep -E "\[(0300|0302)\]" | grep -oE "\[10de:[0-9a-fA-F]{4}\]" | tr -d '[]' | cut -d: -f2 | tr 'A-F' 'a-f' | sort -u || true)
    nomes=""
    if command -v nvidia-smi >/dev/null 2>&1; then
        nomes=$(run_bounded 30 nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | sed 's/^ *//; s/ *$//' | grep -v '^$' | sort -u || true)
    fi
    PERFIL_PCI_ENCONTRADO=$(echo "$pcis" | tr '\n' ' ' | sed 's/ $//')
    PERFIL_NOME_ENCONTRADO=$(echo "$nomes" | paste -sd ';' -)
    n_pci=$(echo "$pcis" | grep -c . || true)
    n_nome=$(echo "$nomes" | grep -c . || true)
    if [ "${n_pci:-0}" -gt 1 ] || [ "${n_nome:-0}" -gt 1 ]; then
        PERFIL_ID="misto"; PERFIL_DESC="GPUs de modelos diferentes no mesmo servidor"
        PERFIL_ORIGEM="lspci/nvidia-smi"
        PERFIL_ALERTA="GPUs de modelos diferentes no mesmo servidor (IDs PCI: ${PERFIL_PCI_ENCONTRADO:-?}; nomes: ${PERFIL_NOME_ENCONTRADO:-?})"
        return 0
    fi
    [ -n "$pcis" ] && l_pci=$(_perfil_por_pci "$pcis")
    [ -n "$nomes" ] && l_nome=$(_perfil_por_nome "$nomes")
    if [ -n "$l_nome" ]; then
        _perfil_set "$l_nome"; PERFIL_ORIGEM="nvidia-smi (nome da GPU)"
        if [ -n "$l_pci" ] && [ "$l_pci" != "$l_nome" ]; then
            id_pci_nome=$(echo "$l_pci" | cut -d'|' -f1)
            PERFIL_AVISO="o ID PCI $pcis corresponde ao perfil $id_pci_nome, mas o nvidia-smi informa '$nomes' (perfil $PERFIL_ID); corrija o ID em perfis_gpu.conf"
        elif [ -z "$l_pci" ] && [ -n "$pcis" ]; then
            PERFIL_AVISO="o ID PCI $pcis nao esta cadastrado para o perfil $PERFIL_ID (cadastrado: $PERFIL_PCI_IDS, ${PERFIL_PCI_STATUS}); atualize perfis_gpu.conf com o lspci deste servidor"
        elif [ "$PERFIL_PCI_STATUS" = "a-confirmar" ]; then
            PERFIL_AVISO="ID PCI $pcis do perfil $PERFIL_ID confirmado neste servidor (estava 'a confirmar' em perfis_gpu.conf); atualize o status para 'log'"
        fi
    elif [ -n "$l_pci" ]; then
        _perfil_set "$l_pci"; PERFIL_ORIGEM="lspci (ID PCI $pcis)"
        if [ -n "$nomes" ]; then
            PERFIL_AVISO="o nome '$nomes' informado pelo nvidia-smi nao casa com o perfil $PERFIL_ID; confirme o perfil e ajuste o nome em perfis_gpu.conf"
        elif [ "$PERFIL_PCI_STATUS" = "a-confirmar" ]; then
            PERFIL_AVISO="ID PCI $pcis do perfil $PERFIL_ID ainda 'a confirmar'; o perfil sera confirmado pelo nome apos instalar o driver"
        fi
    else
        PERFIL_ORIGEM="nenhum perfil corresponde"
        [ -n "$pcis$nomes" ] && PERFIL_AVISO="GPU sem perfil cadastrado (ID PCI: ${PERFIL_PCI_ENCONTRADO:-?}; nome: ${PERFIL_NOME_ENCONTRADO:-?}); usando o comportamento generico"
    fi
    return 0
}

# Grava o perfil detectado em inventario/perfil_gpu.txt (formato VAR=valor, lido com perfil_carregar)
perfil_salvar() {
    local f v; f=$(perfil_file)
    mkdir -p "$(dirname "$f")" 2>/dev/null || true
    {
        echo "# Perfil da GPU detectado pelo GPU-Homolog - $(date '+%Y-%m-%d %H:%M:%S')"
        for v in $_PERFIL_CAMPOS PERFIL_ORIGEM PERFIL_PCI_ENCONTRADO PERFIL_NOME_ENCONTRADO PERFIL_ALERTA PERFIL_AVISO; do
            printf '%s=%q\n' "$v" "${!v}"
        done
    } > "$f" 2>/dev/null || true
    return 0
}

# Carrega o perfil gravado pelo Modulo 1; sem o arquivo (modulo rodando sozinho), detecta na hora
perfil_carregar() {
    local f; f=$(perfil_file)
    _perfil_limpar
    if [ -f "$f" ]; then
        # shellcheck disable=SC1090
        . "$f" 2>/dev/null || perfil_detectar
    else
        perfil_detectar
    fi
    return 0
}

# Uma linha de resumo do perfil, para logs e relatorio
perfil_resumo() {
    if [ "$PERFIL_ID" = "generico" ] || [ "$PERFIL_ID" = "misto" ]; then
        echo "$PERFIL_ID - $PERFIL_DESC (ID PCI: ${PERFIL_PCI_ENCONTRADO:-?}; nome: ${PERFIL_NOME_ENCONTRADO:-?})"
    else
        echo "$PERFIL_ID - $PERFIL_DESC | identificado por: $PERFIL_ORIGEM | CC $PERFIL_CC | CUDA >= $PERFIL_CUDA_MIN | driver >= $PERFIL_DRIVER_MIN | NVSwitch: $PERFIL_NVSWITCH | NVLink: $PERFIL_NVLINK | PCIe Gen$PERFIL_PCIE_GEN"
    fi
}
