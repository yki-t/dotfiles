# dotfiles

個人用の設定ファイル群。Arch Linux をメインに macOS, Windows(WSL) でも利用。

## セットアップ

```bash
git clone https://github.com/yki-t/dotfiles ~/dotfiles
cd ~/dotfiles
bash link.sh
```

`systemd/ttyd.service.d/` の drop-in は `/etc/systemd/system/ttyd.service.d/` に手動で配置し、`sudo systemctl daemon-reload` を実行する。

## 構成

```
.
├── alacritty/          # Alacritty (プラットフォーム別設定)
├── scripts/            # ユーティリティスクリプト
├── windows/            # Windows 固有設定 (PowerShell, AutoHotkey, Windows Terminal)
├── zellij/             # Zellij
├── .vim/               # Vim/Neovim
├── .vimrc
├── .zprofile
├── .zshrc
└── link.sh             # シンボリックリンク作成スクリプト
```
