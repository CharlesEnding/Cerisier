# SigLIP2 image classifier service

Runs on the compute server (needs a CUDA GPU). Used by the Image sorter page via `sorter_url`.

## One-time install (on the compute server)

```sh
cd ~/Cerisier/services/siglip        # adjust to where this folder lives
pip install --user torch transformers pillow   # skip what's already installed; add --break-system-packages if pip refuses
mkdir -p ~/.config/systemd/user
cp cerisier-siglip.service ~/.config/systemd/user/   # edit paths inside if not in ~/Cerisier
systemctl --user daemon-reload
loginctl enable-linger "$USER"       # lets the user service run without a login session
```

The model (`google/siglip2-so400m-patch14-384`) downloads on first start.

## Start / stop

```sh
systemctl --user start cerisier-siglip
systemctl --user stop cerisier-siglip
systemctl --user status cerisier-siglip
journalctl --user -u cerisier-siglip -f     # logs
systemctl --user enable cerisier-siglip     # optional: start at boot
```

Stopping it frees the VRAM for the LLM. Check with `curl http://localhost:8100/health`.

On the laptop, set `sorter_url = http://<compute-server>:8100` in `config/cerisier.conf`.
