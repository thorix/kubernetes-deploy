# sc2-coach

A llama.cpp server that writes the "Coach's take" for `sc2-replays`. It uses the
chart `simple-service`. Only `sc2-replays` may connect to it, and it connects to
nothing, so it cannot download its model.

## Model files

Put these files into the folder that the overlay mounts at `/models`:

| File | SHA-256 |
|---|---|
| `Muse-Glimmer-1.5-30B-UD-Q5_K_M.gguf` | `522167651d54599f1531eff28071d08617be6128256eb2079afae07f0662f349` |
| `dflash/dflash-Muse-Glimmer-1.5-30B-Q8_0.gguf` | `39f9f578c3a57b6280387c65c9f7092ec25d9c72239a3656506bd666c2d2e164` |

User 65534 must be able to read them. Check them with `sha256sum`.

## What the overlay adds

```yaml
nodeSelector:
  kubernetes.io/hostname: gpu-node
persistentVolumes:
  - name: models
    capacity: 50Gi
    accessModes: [ReadOnlyMany]
    hostPath:
      path: /path/to/models
      type: Directory
resources:
  requests: { cpu: 500m, memory: 4Gi }
  limits: { memory: 8Gi, devic.es/dri: 1 }
```

Merge the overlay before this folder. The source of a PersistentVolume cannot be
changed after it is created.

## Sleep

After 10 minutes without work the server takes the model out of memory. The next
request loads it again. `GET /health` and `GET /props` do not wake it, `GET /slots`
does.
