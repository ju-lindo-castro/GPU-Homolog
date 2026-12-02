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
    local logf="/tmp/gpu-homolog-apt-$(echo "$*" | tr -c 'A-Za-z0-9.+-' '_' | head -c 60).log"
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
