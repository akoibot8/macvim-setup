#!/bin/bash
# Intel macOS / MacVim bootstrap. Run as your normal user, never as root.
set -Eeuo pipefail
umask 022
export LC_ALL=C GIT_TERMINAL_PROMPT=0
fail(){ printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log(){ printf '\n==> %s\n' "$*"; }
[[ $(uname -s) == Darwin && $(uname -m) == x86_64 ]] || fail 'Requires Intel macOS.'
[[ $EUID != 0 ]] || fail 'Run as your normal user, not sudo.'
# Node 22 upstream binaries require macOS 11 or newer.
major=$(sw_vers -productVersion | cut -d. -f1)
[[ $major -ge 11 ]] || fail 'macOS 11+ required for this Node 22 / CoC configuration.'
BASE="$HOME/.local/share/macvim-dev"; BIN="$HOME/.local/bin"
mkdir -p "$BASE" "$BIN" "$HOME/.vim/autoload"
export PATH="$BIN:$PATH"
LOCK="$BASE/.setup-lock"; mkdir "$LOCK" 2>/dev/null || fail "Another setup is running (or stale lock: $LOCK)."
TMP=''; MOUNT=''; MARK_CREATED=0
MARK=/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
cleanup(){ local rc=$?; if [[ -n $MOUNT ]]; then hdiutil detach "$MOUNT" >/dev/null 2>&1 || true; fi; if [[ $MARK_CREATED == 1 ]]; then sudo -n rm -f "$MARK" || true; fi; if [[ -n $TMP ]]; then rm -rf "$TMP"; fi; rmdir "$LOCK" || true; exit "$rc"; }
trap cleanup EXIT
trap 'printf "ERROR at line %s (exit %s)\n" "$LINENO" "$?" >&2' ERR
trap 'exit 130' INT; trap 'exit 143' TERM
TMP=$(mktemp -d "${TMPDIR:-/tmp}/macvim-setup.XXXXXXXX")
fetch(){ curl --fail --location --silent --show-error --retry 3 --connect-timeout 20 --proto '=https' --tlsv1.2 "$1" -o "$2"; }
backup(){ if [[ -e $1 ]]; then cp -p "$1" "$1.backup.$(date +%Y%m%d-%H%M%S).$$"; fi; }
# Preserve symlink targets and existing file permissions; backup only on change.
replace(){ local dst=$1 src=$2; if [[ -f $dst ]] && cmp -s "$dst" "$src"; then return; fi; backup "$dst"; if [[ -e $dst || -L $dst ]]; then cat "$src" > "$dst"; else cp "$src" "$dst"; fi; }
managed(){ local dst=$1 content=$2 begin=$3 end=$4; [[ -e $dst ]] || touch "$dst"; awk -v b="$begin" -v e="$end" '$0==b {if(inblock || seen++) exit 2; inblock=1; next} $0==e {if(!inblock) exit 2; inblock=0; next} !inblock {print} END {if(inblock) exit 2}' "$dst" > "$TMP/managed" || fail "Malformed managed block in $dst"; { printf '%s\n' "$begin"; cat "$content"; printf '%s\n' "$end"; } >> "$TMP/managed"; replace "$dst" "$TMP/managed"; }
log 'Checking Apple compiler and SDK'
compiler_ok(){ xcode-select -p >/dev/null 2>&1 && xcrun --find clang >/dev/null 2>&1 && xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1 && xcrun clang --version >/dev/null 2>&1; }
if ! compiler_ok; then
  sudo -n true 2>/dev/null || fail 'Apple CLT installation needs admin authorization. Run sudo -v, then rerun, or provision CLT via MDM.'
  if [[ ! -e $MARK ]]; then sudo -n touch "$MARK"; MARK_CREATED=1; fi
  softwareupdate --list > "$TMP/updates" 2>&1 || { cat "$TMP/updates" >&2; fail 'Cannot list Apple updates.'; }
  label=$(sed -nE 's/^[[:space:]]*\*[[:space:]]*Label:[[:space:]]*(Command Line Tools.*)$/\1/p' "$TMP/updates" | tail -1)
  [[ -n $label ]] || fail 'Apple did not offer CLT through softwareupdate; install the Apple CLT package and rerun.'
  sudo -n softwareupdate --install "$label" --verbose
  compiler_ok || { sudo -n xcode-select --switch /Library/Developer/CommandLineTools; compiler_ok; } || fail 'Compiler/SDK unavailable after installation.'
fi
xcrun clang --version; xcrun clang++ --version; git --version
log 'Installing or detecting MacVim'
APP=''
for candidate in "${MACVIM_APP:-}" /Applications/MacVim.app "$HOME/Applications/MacVim.app" "$HOME/MyDownloads/MacVim.app"; do
  if [[ -n $candidate && -x $candidate/Contents/MacOS/Vim ]]; then APP=$candidate; break; fi
done
if [[ -z $APP ]]; then
  mkdir -p "$HOME/Applications"
  fetch https://github.com/macvim-dev/macvim/releases/download/release-183/MacVim.dmg "$TMP/MacVim.dmg"
  MOUNT="$TMP/mount"; mkdir "$MOUNT"
  hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT" "$TMP/MacVim.dmg" >/dev/null
  codesign --verify --deep --strict "$MOUNT/MacVim.app"
  ditto "$MOUNT/MacVim.app" "$HOME/Applications/MacVim.app"
  hdiutil detach "$MOUNT" >/dev/null; MOUNT=''
  APP="$HOME/Applications/MacVim.app"
fi
VIM="$APP/Contents/MacOS/Vim"
"$VIM" --version | head -n 8 || true
"$VIM" -N -u NONE -i NONE -n -es -c 'if !has("patch-9.0.0438") || !has("job") || !has("channel") || !has("timers") || !has("textprop") || !has("popupwin") | cquit | endif' -c 'qa!' || fail 'Existing MacVim lacks CoC requirements; upgrade MacVim and rerun.'
# Generate a terminal launcher with shell-safe quoting, without replacing system Vim.
{ printf '#!/bin/bash\nexec %q -v "$@"\n' "$VIM"; } > "$TMP/mvim"
replace "$BIN/mvim" "$TMP/mvim"; chmod +x "$BIN/mvim"
log 'Installing CMake and Ninja'
CMAKE_BIN=''
APPDIR="$HOME/.local/apps"
mkdir -p "$APPDIR"
cmake_ok(){ [[ -x $1/Contents/bin/cmake ]] && "$1/Contents/bin/cmake" --version >/dev/null 2>&1; }
# Prefer durable installations, never a transient mounted image.
for candidate in "${CMAKE_APP:-}" "$APPDIR/CMake.app" "$HOME/MyDownloads/CMake.app" /Applications/CMake.app "$HOME/Applications/CMake.app" "$HOME/Downloads/CMake.app"; do
  if [[ -n $candidate ]] && cmake_ok "$candidate"; then CMAKE_BIN="$candidate/Contents/bin"; break; fi
done
if [[ -z $CMAKE_BIN ]]; then
  existing=$(command -v cmake || true)
  if [[ -n $existing && $existing != /Volumes/* ]] && "$existing" --version >/dev/null 2>&1; then CMAKE_BIN=$(dirname "$existing"); fi
fi
if [[ -z $CMAKE_BIN ]]; then
  cmake_asset=cmake-4.5.1-macos-universal.dmg
  cmake_url=https://github.com/Kitware/CMake/releases/download/v4.5.1
  dmg=''
  for candidate in "${CMAKE_DMG:-}" "$HOME/MyDownloads/$cmake_asset" "$HOME/Downloads/$cmake_asset"; do
    if [[ -n $candidate && -f $candidate && -r $candidate ]]; then dmg=$candidate; break; fi
  done
  source_app=''
  # Only inspect explicitly named CMake image roots, not /Volumes recursively.
  for candidate in /Volumes/cmake-*-macos-*/CMake.app; do
    if cmake_ok "$candidate"; then source_app=$candidate; break; fi
  done
  if [[ -z $source_app ]]; then
    if [[ -z $dmg ]]; then
      dmg="$TMP/$cmake_asset"
      fetch "$cmake_url/$cmake_asset" "$dmg"
      fetch "$cmake_url/cmake-4.5.1-SHA-256.txt" "$TMP/cmake-checksums"
      (cd "$TMP"; awk -v f="$cmake_asset" '$2==f || $2=="*"f {print}' cmake-checksums > cmake-check; [[ -s cmake-check ]] && shasum -a 256 -c cmake-check) || fail 'CMake checksum verification failed.'
    fi
    MOUNT="$TMP/cmake-mount"; mkdir "$MOUNT"
    hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT" "$dmg" >/dev/null
    source_app="$MOUNT/CMake.app"
  fi
  codesign --verify --deep --strict "$source_app" || fail 'CMake application signature verification failed.'
  cmake_ok "$source_app" || fail 'CMake on the image cannot execute on this Mac.'
  installed=0
  for destroot in "$APPDIR" "$HOME/Applications" "$HOME/MyDownloads"; do
    mkdir -p "$destroot" 2>/dev/null || continue
    stage=$(mktemp -d "$destroot/.cmake-install.XXXXXXXX" 2>/dev/null) || continue
    if ditto "$source_app" "$stage/CMake.app" && cmake_ok "$stage/CMake.app"; then
      dest="$destroot/CMake.app"
      if [[ -e $dest || -L $dest ]]; then
        if ! mv "$dest" "$dest.backup.$(date +%Y%m%d-%H%M%S).$$"; then rm -rf "$stage"; continue; fi
      fi
      if mv "$stage/CMake.app" "$dest"; then
        rmdir "$stage" || true
        CMAKE_BIN="$dest/Contents/bin"; installed=1; break
      fi
    fi
    rm -rf "$stage"
  done
  [[ $installed == 1 ]] || fail 'CMake works on the image, but no user-local application directory accepted the copy. Check filesystem permissions or device policy.'
  if [[ -n $MOUNT ]]; then hdiutil detach "$MOUNT" >/dev/null; MOUNT=''; fi
fi
export PATH="$CMAKE_BIN:$PATH"
if ! ninja --version >/dev/null 2>&1; then
  fetch https://github.com/ninja-build/ninja/releases/download/v1.13.1/ninja-mac.zip "$TMP/ninja.zip"
  mkdir "$TMP/ninja"; unzip -q "$TMP/ninja.zip" -d "$TMP/ninja"
  install -m 755 "$TMP/ninja/ninja" "$BIN/ninja"
fi
cmake --version; ninja --version
log 'Installing or detecting GitHub CLI'
if ! gh --version >/dev/null 2>&1; then
  gh_version=2.106.1
  gh_asset="gh_${gh_version}_macOS_amd64.zip"
  gh_url="https://github.com/cli/cli/releases/download/v${gh_version}"
  fetch "$gh_url/$gh_asset" "$TMP/$gh_asset"
  fetch "$gh_url/gh_${gh_version}_checksums.txt" "$TMP/gh-checksums"
  (cd "$TMP"; awk -v f="$gh_asset" '$2==f || $2=="*"f {print}' gh-checksums > gh-check; [[ -s gh-check ]] && shasum -a 256 -c gh-check) || fail 'GitHub CLI checksum verification failed.'
  mkdir "$TMP/gh-extract"
  unzip -q "$TMP/$gh_asset" -d "$TMP/gh-extract"
  gh_candidate="$TMP/gh-extract/gh_${gh_version}_macOS_amd64/bin/gh"
  [[ -x $gh_candidate ]] && "$gh_candidate" --version || fail 'Downloaded GitHub CLI cannot run on this Mac.'
  install -m 755 "$gh_candidate" "$BIN/gh"
fi
gh --version || fail 'GitHub CLI verification failed.'
log 'Installing NVM and Node.js 22'
export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
if [[ ! -s $NVM_DIR/nvm.sh ]]; then
  [[ ! -e $NVM_DIR || -d $NVM_DIR ]] || fail 'NVM_DIR is not a directory.'
  fetch https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh "$TMP/nvm-install.sh"
  PROFILE=/dev/null METHOD=script bash "$TMP/nvm-install.sh"
fi
set +u; . "$NVM_DIR/nvm.sh" --no-use
# Keep an already installed supported v22; otherwise fetch the newest v22 binary.
if ! nvm use 22 >/dev/null 2>&1 || ! node -e 'const [a,b]=process.versions.node.split(".").map(Number);process.exit(a===22&&b>=15?0:1)'; then nvm install -b 22; fi
nvm use 22
if [[ $(nvm version default) == N/A ]]; then nvm alias default 22; fi
set -u
NODE=$(command -v node); node --version; npm --version
node -e 'const [a,b]=process.versions.node.split(".").map(Number);process.exit(a===22&&b>=15?0:1)' || fail 'Node >=22.15 required.'
log 'Installing command-line search tools'
if ! rg --version >/dev/null 2>&1; then
  url=https://github.com/BurntSushi/ripgrep/releases/download/14.1.1/ripgrep-14.1.1-x86_64-apple-darwin.tar.gz
  fetch "$url" "$TMP/rg.tar.gz"; fetch "$url.sha256" "$TMP/rg.sha256"
  expected=$(awk 'NR==1{print $1}' "$TMP/rg.sha256"); actual=$(shasum -a 256 "$TMP/rg.tar.gz" | awk '{print $1}')
  [[ $expected == "$actual" ]] || fail 'ripgrep checksum mismatch.'
  tar -xzf "$TMP/rg.tar.gz" -C "$TMP"; install -m 755 "$TMP/ripgrep-14.1.1-x86_64-apple-darwin/rg" "$BIN/rg"
fi
if ! command -v fzf >/dev/null 2>&1 || ! fzf --version >/dev/null 2>&1; then
  fetch https://github.com/junegunn/fzf/releases/download/v0.60.3/fzf-0.60.3-darwin_amd64.tar.gz "$TMP/fzf.tar.gz"
  mkdir "$TMP/fzf"; tar -xzf "$TMP/fzf.tar.gz" -C "$TMP/fzf"; install -m 755 "$TMP/fzf/fzf" "$BIN/fzf"
fi
rg --version; fzf --version
log 'Detecting clangd'
CLANGD=''
for candidate in "$(command -v clangd || true)" "$(xcrun --find clangd 2>/dev/null || true)" "$BASE/clangd/bin/clangd"; do
  if [[ -n $candidate && -x $candidate ]] && "$candidate" --version >/dev/null 2>&1; then CLANGD=$candidate; break; fi
done
if [[ -z $CLANGD ]]; then
  fetch https://github.com/clangd/clangd/releases/download/19.1.2/clangd-mac-19.1.2.zip "$TMP/clangd.zip"
  ditto -x -k "$TMP/clangd.zip" "$TMP/clangd-extract"
  candidate=$(find "$TMP/clangd-extract" -type f -name clangd -print | head -1)
  [[ -n $candidate ]] || fail 'clangd missing in archive.'
  "$candidate" --version
  [[ ! -e $BASE/clangd ]] || fail 'Existing broken managed clangd directory; move it aside and rerun.'
  mv "$(dirname "$(dirname "$candidate")")" "$BASE/clangd"; CLANGD="$BASE/clangd/bin/clangd"
fi
"$CLANGD" --version
log 'Installing vim-plug'
PLUG="$HOME/.vim/autoload/plug.vim"
if [[ ! -s $PLUG ]]; then fetch https://raw.githubusercontent.com/junegunn/vim-plug/master/plug.vim "$TMP/plug.vim"; replace "$PLUG" "$TMP/plug.vim"; fi
# Isolate managed plugins from existing vim-plug declarations; install through
# a separate registry and add runtime paths at startup.
PLUGDIR="$BASE/plugins"
mkdir -p "$PLUGDIR"
cat > "$TMP/bootstrap.vim" <<'VIMRC'
set nocompatible
call plug#begin($MACVIM_SETUP_PLUGDIR)
Plug 'junegunn/fzf'
Plug 'junegunn/fzf.vim'
Plug 'neoclide/coc.nvim', {'branch': 'release'}
call plug#end()
VIMRC
export MACVIM_SETUP_PLUGDIR="$PLUGDIR"
log 'Installing Vim plugins'
"$VIM" -N -u "$TMP/bootstrap.vim" -i NONE -n -es -V1"$TMP/plug.log" -c 'PlugInstall --sync' -c 'qa!' || { cat "$TMP/plug.log" >&2; fail 'PlugInstall failed.'; }
[[ -s $PLUGDIR/fzf/plugin/fzf.vim && -s $PLUGDIR/fzf.vim/plugin/fzf.vim && -s $PLUGDIR/coc.nvim/build/index.js ]] || fail 'Plugin files missing after installation.'
# Dedicated runtime paths do not reset the user's existing g:plugs registry.
cat > "$TMP/config.vim" <<'VIMRC'
set nocompatible
set hidden
set updatetime=300
set signcolumn=yes
set completeopt=menuone,noselect
filetype plugin indent on
syntax enable
let s:base = expand('~/.local/share/macvim-dev/plugins')
for s:p in ['fzf', 'fzf.vim', 'coc.nvim']
  execute 'set runtimepath^=' . fnameescape(s:base . '/' . s:p)
endfor
let $PATH = expand('~/.local/bin') . ':' . readfile(expand('~/.local/share/macvim-dev/cmake-path'))[0] . ':' . $PATH
let g:coc_node_path = readfile(expand('~/.local/share/macvim-dev/node-path'))[0]
let g:coc_user_config = get(g:, 'coc_user_config', {})
let g:coc_user_config['clangd.path'] = readfile(expand('~/.local/share/macvim-dev/clangd-path'))[0]
let g:coc_user_config['clangd.checkUpdates'] = v:false
let $FZF_DEFAULT_COMMAND = 'rg --files --hidden --glob "!.git"'
let mapleader = ' '
let g:fzf_layout = {'window': {'width': 0.9, 'height': 0.8}}
inoremap <silent><expr> <Tab> coc#pum#visible() ? coc#pum#next(1) : (col('.') <= 1 <Bar><Bar> getline('.')[col('.')-2] =~# '\s') ? "\<Tab>" : coc#refresh()
inoremap <silent><expr> <S-Tab> coc#pum#visible() ? coc#pum#prev(1) : "\<C-h>"
inoremap <silent><expr> <CR> coc#pum#visible() ? coc#pum#confirm() : "\<CR>"
inoremap <silent><expr> <C-Space> coc#refresh()
nmap <silent> gd <Plug>(coc-definition)
nmap <silent> gy <Plug>(coc-type-definition)
nmap <silent> gi <Plug>(coc-implementation)
nmap <silent> gr <Plug>(coc-references)
nmap <silent> [g <Plug>(coc-diagnostic-prev)
nmap <silent> ]g <Plug>(coc-diagnostic-next)
nmap <silent> <leader>rn <Plug>(coc-rename)
" Remove obsolete formatting shortcuts from previous configurations.
silent! nunmap <leader>f
silent! xunmap <leader>f
silent! nunmap <leader>fm
silent! xunmap <leader>fm
nmap <silent> K <Plug>(coc-diagnostic-info)
nnoremap <silent> gh :call CocActionAsync('doHover')<CR>
nnoremap <silent> <leader>h :call CocActionAsync('doHover')<CR>
nnoremap <silent> <C-p> :Files<CR>
nnoremap <silent> <leader>fg :Files<CR>
nnoremap <silent> <leader>ff :Files<CR>
nnoremap <silent> <leader>g :Rg<CR>
nnoremap <silent> <leader>rg :Rg<CR>
nnoremap <silent> <leader>fh :History<CR>
nnoremap <silent> <leader>fb :Buffers<CR>
nnoremap <silent> <leader>dd :CocList diagnostics<CR>
nnoremap <silent> <leader>ss :CocList symbols<CR>
nnoremap <silent> <leader>ca :CocAction<CR>
nnoremap <silent> <leader>t :vert terminal<CR>
tnoremap <Esc><Esc> <C-w>N
VIMRC
printf '%s\n' "$NODE" > "$TMP/node-path"; replace "$BASE/node-path" "$TMP/node-path"
printf '%s\n' "$CLANGD" > "$TMP/clangd-path"; replace "$BASE/clangd-path" "$TMP/clangd-path"
printf '%s\n' "$CMAKE_BIN" > "$TMP/cmake-path"; replace "$BASE/cmake-path" "$TMP/cmake-path"
replace "$BASE/config.vim" "$TMP/config.vim"
printf '%s\n' 'execute "source " . fnameescape(expand("~/.local/share/macvim-dev/config.vim"))' > "$TMP/vimblock"
managed "$HOME/.vimrc" "$TMP/vimblock" '" BEGIN MACVIM DEV SETUP' '" END MACVIM DEV SETUP'
{ printf 'export NVM_DIR=%q\n' "$NVM_DIR"; if [[ -n $CMAKE_BIN ]]; then printf 'export PATH=%q:"$PATH"\n' "$CMAKE_BIN"; fi; cat <<'ZSH'
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
export PATH="$HOME/.local/bin:$PATH"
# Both commands use MacVim in this terminal, not the GUI or Apple system Vim.
alias mvim='"$HOME/.local/bin/mvim"'
alias vim='"$HOME/.local/bin/mvim"'
alias vi='"$HOME/.local/bin/mvim"'
ZSH
} > "$TMP/zshblock"
ZSHRC="${ZDOTDIR:-$HOME}/.zshrc"
managed "$ZSHRC" "$TMP/zshblock" '# BEGIN MACVIM DEV SETUP' '# END MACVIM DEV SETUP'
log 'Installing coc-clangd and verifying plugin startup'
# Use CoC extension package manager directory directly, preserving package.json.
# Respect default CoC data location (existing custom roots are checked below).
cat > "$TMP/verify.vim" <<'VIMRC'
if !exists(':CocInstall') || !exists(':Files') || !exists(':Rg') | cquit 11 | endif
if !executable(g:coc_node_path) || !executable(g:coc_user_config['clangd.path']) | cquit 12 | endif
call writefile([coc#util#get_data_home()], $MACVIM_SETUP_COCROOT)
qa!
VIMRC
export MACVIM_SETUP_COCROOT="$TMP/cocroot"
"$VIM" -N -u "$HOME/.vimrc" -i NONE -n -es -V1"$TMP/vim.log" -S "$TMP/verify.vim" || { cat "$TMP/vim.log" >&2; fail 'Vim configuration verification failed.'; }
COCROOT="$(cat "$TMP/cocroot")/extensions"; mkdir -p "$COCROOT"
if [[ ! -s $COCROOT/node_modules/coc-clangd/package.json ]]; then
  # CoC discovers npm extensions from this directory and its dependency manifest.
  if [[ ! -f $COCROOT/package.json ]]; then printf '{"private":true,"dependencies":{}}\n' > "$COCROOT/package.json"; fi
  backup "$COCROOT/package.json"
  npm install --prefix "$COCROOT" --save --no-audit --no-fund coc-clangd
fi
[[ -s $COCROOT/node_modules/coc-clangd/package.json ]] || fail 'coc-clangd package missing after installation.'
node -e 'console.log("coc-clangd",require(process.argv[1]).version)' "$COCROOT/node_modules/coc-clangd/package.json"
log 'Verifying CMake and Ninja together'
mkdir -p "$TMP/build-test"
cat > "$TMP/build-test/CMakeLists.txt" <<'CMAKE'
cmake_minimum_required(VERSION 3.16)
project(BootstrapCheck LANGUAGES CXX)
add_executable(check main.cpp)
CMAKE
printf 'int main() { return 0; }\n' > "$TMP/build-test/main.cpp"
cmake -S "$TMP/build-test" -B "$TMP/build-test/build" -G Ninja -DCMAKE_CXX_COMPILER="$(xcrun --find clang++)"
cmake --build "$TMP/build-test/build"
"$TMP/build-test/build/check"
log 'Running C++ compiler and clangd smoke tests'
cat > "$TMP/main.cpp" <<'CPP'
#include <vector>
int main() { std::vector<int> v{1, 2}; return v.size() == 2 ? 0 : 1; }
CPP
xcrun clang++ -std=c++17 -Wall -Wextra "$TMP/main.cpp" -o "$TMP/test-cpp"; "$TMP/test-cpp"
printf '%s\n' '-std=c++17' > "$TMP/compile_flags.txt"
"$CLANGD" --check="$TMP/main.cpp" --log=error > "$TMP/clangd.log" 2>&1 || { cat "$TMP/clangd.log" >&2; fail 'clangd C++ check failed.'; }
rg --files "$TMP" | grep -q 'main.cpp' || fail 'ripgrep smoke test failed.'
[[ $(printf 'alpha\nbeta\n' | fzf --filter beta) == beta ]] || fail 'fzf smoke test failed.'
/bin/zsh -n "$ZSHRC"
log 'Setup completed. Open a new terminal or run: source ~/.zshrc'
printf 'Launch with: mvim . (or vim .)\nManaged files: %s\n' "$BASE"
printf 'For real projects, generate compile_commands.json (CMake: -DCMAKE_EXPORT_COMPILE_COMMANDS=ON).\n'
