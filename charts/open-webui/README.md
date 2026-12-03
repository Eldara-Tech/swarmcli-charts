# open-webui

TODO describe what this chart deploys.

## Installing

```bash
swarmcli charts install open-webui swarmcli-charts/open-webui
```

## Values

| Key | Default | Description |
|-----|---------|-------------|
| `image.repository` | `nginx` | Container image |
| `image.tag` | `""` | Image tag — defaults to `appVersion` |
| `replicas` | `1` | Number of replicas |
| `labels` | `{}` | Extra deploy labels |
