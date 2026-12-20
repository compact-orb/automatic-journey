# shellcheck shell=bash
# Shared parameterized curl mock for offline shell test suites.

install_mock_curl() {
    local bin_dir="${1}"

    mkdir --parents "${bin_dir}"
    cat << 'EOF' > "${bin_dir}/curl"
#!/usr/bin/env bash
set -euo pipefail

if [[ -n "${CURL_ARGS_LOG:-}" ]]; then
    printf '%s\n' "${@}" > "${CURL_ARGS_LOG}"
fi

is_head=0
out=""
url=""
while (( ${#} > 0 )); do
    case "${1}" in
        --head|-I)
            is_head=1
            shift
            ;;
        --output|-o)
            out="${2}"
            shift 2
            ;;
        --connect-timeout|--header|--max-time|--proto|--proto-redir|\
        --retry|--retry-delay)
            shift 2
            ;;
        -*)
            shift
            ;;
        *)
            url="${1}"
            shift
            ;;
    esac
done

file_name="${url##*/}"
if [[ -n "${CURL_LOG:-}" ]]; then
    if (( is_head == 1 )); then
        printf 'HEAD %s\n' "${url}" >> "${CURL_LOG}"
    else
        printf 'GET %s\n' "${url}" >> "${CURL_LOG}"
    fi
fi

if [[ "${CURL_SHOULD_FAIL:-0}" == "1" ]] ||
    [[ -n "${CURL_FAIL_ON:-}" && "${CURL_FAIL_ON}" == "${file_name}" ]]; then
    exit 22
fi

if (( is_head == 1 )); then
    if [[ "${CURL_HEAD_FAIL:-0}" == "1" ]]; then
        exit 22
    fi
    printf 'HTTP/1.1 200 OK\r\n'
    if [[ -n "${CURL_HEAD_CONTENT_LENGTH:-}" ]]; then
        printf 'Content-Length: %s\r\n' "${CURL_HEAD_CONTENT_LENGTH}"
    fi
    printf '\r\n'
    exit 0
fi

if [[ -n "${out}" ]]; then
    if [[ -n "${CURL_FIXTURES_DIR:-}" ]]; then
        cp "${CURL_FIXTURES_DIR}/${file_name}" "${out}"
    else
        printf '%s\n' "${CURL_STATIC_BODY:-mock-curl-payload}" > "${out}"
    fi
fi
EOF
    chmod +x "${bin_dir}/curl"
}
