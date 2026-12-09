#!/bin/bash
set -e
shopt -s expand_aliases
alias cX='local - && set +x'

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source <(sed -n '/^cAddJsonKeyVal() {/,/^ }/p' "$script_dir/rtl2mqtt.sh")

check() {
    local expected=$1 actual
    shift
    actual=$(cAddJsonKeyVal "$@")
    if [[ $actual != "$expected" ]]; then
        printf 'Expected: %s\nActual:   %s\n' "$expected" "$actual" >&2
        exit 1
    fi
}

check '{*SENSOR*:*station*,*temperature*:12}' -b BEGINNING SENSOR station '{*temperature*:12}'
check '{*zero*:0,*new*:*value*,*one*:1}' -b one new value '{*zero*:0,*one*:1}'
check '{*SENSOR*:*new*,*temperature*:12}' SENSOR new '{*SENSOR*:*old*,*temperature*:12}'
check '{"one":22,"two":"xx"}' one 22 '{"one":1,"two":"xx"}'
check '{"one":1,"two":"new"}' two new '{"one":1,"two":"old"}'
check '{"one":3,"two":2}' one 3 '{"one":-1.25e+2,"two":2}'
check '{"one":3,"two":2}' one 3 '{"one":null,"two":2}'
check '{"one":"new","two":2}' one new '{"one":"escaped \"quote\"","two":2}'
check '{"a.b":3,"axb":1}' 'a.b' 3 '{"a.b":2,"axb":1}'
check '{"one":1}' -n missing '' '{"one":1}'
check '{"new":"value"}' new value '{}'

data='{*temperature*:12}'
cAddJsonKeyVal -b BEGINNING SENSOR station
[[ $data == '{*SENSOR*:*station*,*temperature*:12}' ]]
