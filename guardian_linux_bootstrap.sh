#!/usr/bin/env bash
set -euo pipefail
umask 077

SCRIPTS_DIR="/root/scripts"

BOOTSTRAP_URL="https://raw.githubusercontent.com/IT4You-Scripts/Guardian360_Linux/main/guardian_linux_bootstrap.sh"
BOOTSTRAP_PATH="$(realpath "$0")"
BOOTSTRAP_TMP="$SCRIPTS_DIR/.guardian_linux_bootstrap.tmp"

CORE_URL="https://raw.githubusercontent.com/IT4You-Scripts/Guardian360_Linux/main/guardian_linux.sh"
CORE_PATH="$SCRIPTS_DIR/guardian_linux.sh"
TMP_PATH="$SCRIPTS_DIR/.guardian_linux.tmp"

EXPECTED_JQ_VERSION="jq-1.6"
JQ_PATH="/usr/local/bin/jq"
JQ_TMP="/usr/local/bin/.jq.download"
JQ_URL="https://github.com/stedolan/jq/releases/download/jq-1.6/jq-linux64"
# SHA-256 do binário jq-linux64 da versão 1.6
JQ_SHA256="af986793a515d500ab2d35f8d2aecd656e764504b789b66d7e1a0b727a124c44"

mkdir -p "$SCRIPTS_DIR"

# Obs.: não há trava aqui. A execução única é controlada pelo script principal
# (trava por PID), que não deixa descritor aberto para processos filhos.

# ------------------------------------------------------------
# Baixa um script e só aceita se estiver íntegro:
# - download concluído e arquivo não vazio
# - começa com #!
# - sem finais de linha do Windows (CRLF), que quebram o bash
# - sintaxe válida (bash -n)
# ------------------------------------------------------------
fetch_script() {
    local url="$1" tmp="$2"
    rm -f "$tmp"

    if ! curl -fsSL --connect-timeout 20 --max-time 120 "$url" -o "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    if [[ ! -s "$tmp" ]]; then
        rm -f "$tmp"; return 1
    fi
    if ! head -c 2 "$tmp" | grep -q '^#!'; then
        echo "Aviso: arquivo baixado não é um script (sem #!): $url"
        rm -f "$tmp"; return 1
    fi
    if grep -q $'\r' "$tmp"; then
        echo "Aviso: arquivo baixado com finais de linha do Windows (CRLF): $url"
        rm -f "$tmp"; return 1
    fi
    if ! bash -n "$tmp" 2>/dev/null; then
        echo "Aviso: arquivo baixado com erro de sintaxe: $url"
        rm -f "$tmp"; return 1
    fi
    chmod 700 "$tmp"
    return 0
}

# ------------------------------------------------------------
# Auto-atualização do próprio bootstrap
# ------------------------------------------------------------
# Evita loop infinito: só roda se a variável não estiver definida
if [[ -z "${GUARDIAN_BOOTSTRAP_UPDATED:-}" ]]; then
    if fetch_script "$BOOTSTRAP_URL" "$BOOTSTRAP_TMP"; then
        if ! cmp -s "$BOOTSTRAP_TMP" "$BOOTSTRAP_PATH"; then
            mv -f "$BOOTSTRAP_TMP" "$BOOTSTRAP_PATH"
            echo "Bootstrap atualizado — relançando..."
            export GUARDIAN_BOOTSTRAP_UPDATED=1
            exec "$BOOTSTRAP_PATH" "$@"
        else
            rm -f "$BOOTSTRAP_TMP"
            echo "Bootstrap já está atualizado"
        fi
    else
        echo "Aviso: não foi possível baixar/validar o bootstrap; mantendo a versão local"
    fi
fi

# ------------------------------------------------------------
# Validar jq
# ------------------------------------------------------------
validate_jq() {
    if ! command -v jq >/dev/null 2>&1; then return 1; fi
    if [[ "$(jq --version 2>/dev/null)" != "$EXPECTED_JQ_VERSION" ]]; then return 1; fi
    if [[ "$(echo '{"status":"ok"}' | jq -r '.status' 2>/dev/null)" != "ok" ]]; then return 1; fi
    return 0
}

install_jq() {
    # Baixa e confere o hash ANTES de mexer em qualquer coisa instalada
    rm -f "$JQ_TMP"
    curl -fsSL --connect-timeout 20 --max-time 180 "$JQ_URL" -o "$JQ_TMP"

    local got
    got="$(sha256sum "$JQ_TMP" | cut -d' ' -f1)"
    if [[ "$got" != "$JQ_SHA256" ]]; then
        echo "Falha: SHA-256 do jq baixado não confere"
        rm -f "$JQ_TMP"
        return 1
    fi

    if dpkg -l 2>/dev/null | grep -q "^ii  jq "; then
        apt remove jq -y >/dev/null 2>&1 || true
    fi

    chmod +x "$JQ_TMP"
    mv -f "$JQ_TMP" "$JQ_PATH"

    export PATH="/usr/local/bin:$PATH"
    hash -r
}

if ! validate_jq; then
    install_jq || true
fi

if ! validate_jq; then
    echo "Falha ao validar JSON Query (jq)"
    exit 1
fi

echo "JSON Query (jq) validado"

# ------------------------------------------------------------
# Baixar core (sem rede ou download inválido: usa o core local, se existir)
# ------------------------------------------------------------
if fetch_script "$CORE_URL" "$TMP_PATH"; then
    mv -f "$TMP_PATH" "$CORE_PATH"
    echo "O script guardian-linux.sh foi devidamente atualizado"
elif [[ -x "$CORE_PATH" ]]; then
    echo "Aviso: não foi possível atualizar o script principal; usando a versão local"
else
    echo "Falha: script principal não disponível (sem rede e sem cópia local)"
    exit 1
fi

# ------------------------------------------------------------
# Executar core
# ------------------------------------------------------------
echo "Executando o script principal..."

exec "$CORE_PATH" "$@"
