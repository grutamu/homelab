# gpu-host: 1Password access

`op` on gpu-host uses a 1Password service account named `gpu-host`, which can
read and write items in the `docker` vault. It can't see any other vault.
It needs no sign-in, for `zbardwell` and for root:

```bash
op read op://docker/<item>/<field>
op run --env-file=.env.tpl -- <command>
op item edit <item> --vault docker '<field>[password]=<value>'
```

Most `op item` commands need `--vault docker` with a service account.

**Everything running as `zbardwell` has this access**, including Claude Code and
T3 Code agents, and so does any container that can read `/run/secrets`. The one
exception is the local model in its `claude-qwen` sandbox, which can't see the
token ([`local-llm-ops.md`](local-llm-ops.md)). 1Password keeps an item's earlier
versions, so an overwritten value can be restored from its history.

docker-01 is separate: it reads the same vault through its own read-only Connect
token (`docker/1password/`).

## Create or replace the token

A service account's vaults and permissions are fixed when it is created, so
changing them also means making a new one. From a workstation signed in to `op`:

```bash
op service-account create gpu-host --vault docker:read_items,write_items
```

It prints the token once. In a checkout of this repo, put it into the encrypted
file. This needs only the public keys in `.sops.yaml`, so it works on any machine:

```bash
read -rs TOKEN    # paste, then Enter
printf 'op_service_account_token: %s\n' "$TOKEN" \
  | sops encrypt --filename-override secrets/gpu-host-1password.yaml \
      --input-type yaml --output-type yaml /dev/stdin > /tmp/op.yaml \
  && mv /tmp/op.yaml secrets/gpu-host-1password.yaml
unset TOKEN
```

Merge that, then run `make deploy-gpu-host` or wait for the Wednesday upgrade.
Delete the old service account on 1password.com (Developer → Service Accounts)
once `op whoami` works on gpu-host.

## Revoke

Delete the service account on 1password.com. That takes effect without a deploy.
If gpu-host may have been compromised, also rotate what is in the `docker` vault.
