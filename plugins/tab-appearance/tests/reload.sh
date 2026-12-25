#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
scenarios=$(mktemp -d)
cat > "$scenarios/restore.txt" <<'SCENARIO'
ready
layout studio
tabs vertical
tabs autohide off
rename "Same title"
tab new
rename "Same title"
split right
ready
carly open
carly lua "api=plugins['tab-appearance']; p=await(api.prepare_tab(cx.session:tabs()[2].id)); return p"
carly ok
carly lua "return await(api.style_tab(p.target,{icon={kind='emoji',value='🦊'},background={kind='color',value='#245852'}}))"
carly ok
carly close
shot before
plugins load "."
wait 500
shot after
carly open
carly lua "api=plugins['tab-appearance']; p=await(api.prepare_tab(cx.session:tabs()[2].id)); assert(p.icon=='emoji 🦊' and p.background=='color #245852'); return p.tab"
carly ok
carly lua "assert(cx.layout:move(cx.session:focused(),cx.session:tabs()[1].pane,'right')); return true"
carly ok
carly close
wait 1800
shot moved
carly open
carly lua "q=await(api.prepare_tab(cx.session:tabs()[1].id)); assert(q.tab~=p.tab and q.icon=='default' and q.background=='default'); return q"
carly ok
carly lua "return await(api.style_tab(p.target,{background={kind='default'}}))"
carly ok
carly close
plugins load "."
wait 500
shot icon-only
carly open
carly lua "p=await(plugins['tab-appearance'].prepare_tab(cx.session:tabs()[2].id)); assert(p.icon=='emoji 🦊' and p.background=='default'); return p"
carly ok
carly lua "return await(plugins['tab-appearance'].style_tab(p.target,{background={kind='dots',value='#493775'}}))"
carly ok
carly lua "p=await(plugins['tab-appearance'].prepare_tab(cx.session:tabs()[2].id)); assert(p.icon=='emoji 🦊' and p.background=='dots #493775'); return p"
carly ok
carly lua "local api=plugins['tab-appearance']; q=await(api.prepare_tab(cx.session:tabs()[1].id)); return await(api.style_tab(q.target,{icon={kind='emoji',value='🌲'}}))"
carly ok
carly close
tab 2
palette "Tab appearance:"
shot commands
key Escape
palette "Tab appearance: reset"
key Enter
wait 500
carly open
carly lua "return await(plugins['tab-appearance'].style_tab(p.target,{icon={kind='emoji',value='🦊'}}))"
carly last "Missing or stale target"
carly close
plugins load "."
wait 500
shot defaults
carly open
carly lua "p=await(plugins['tab-appearance'].prepare_tab(cx.session:tabs()[2].id)); assert(p.icon=='default' and p.background=='default'); return p"
carly ok
carly lua "q=await(plugins['tab-appearance'].prepare_tab(cx.session:tabs()[1].id)); assert(q.icon=='emoji 🌲'); return q"
carly ok
SCENARIO
tern plugin test . "$scenarios/restore.txt" --out "$scenarios/shots"
