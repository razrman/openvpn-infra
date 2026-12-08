# openvpn-infra

Private OpenVPN server for John's AWS account. A Windows 11 PC at home runs [Jan.ai](https://jan.ai) with the Local API Server on (OpenAI-compatible, port 1337). A remote Linux machine, not on that LAN, needs to call it. Both machines connect to this server as clients and can reach each other on the tunnel, so the Linux machine calls `http://<PC VPN IP>:1337`.

The tunnel is split. Clients route only the VPN subnet here. Home and office internet traffic does not go through AWS.

Account `457504029722`, region `us-west-2`. OpenTofu `1.13.9` (the pin is `infra/.opentofu-version`). The provider refuses any other account.

This repository is public. Client profiles and `infra/bootstrap/terraform.tfstate` are secret. Both are gitignored. Do not paste a profile into an Actions log, a pull request, or a chat.

**What changed.** The server is a `t4g.micro`. A Packer image named `openvpn-base-<date>` can preinstall `openvpn`, `iptables-nft`, and the CloudWatch agent so cloud-init does not spend several minutes in `dnf`. The image has no certificates and no SSH keys. Apply bootstrap, run **Build AMI**, then Infra up. Before that image exists, Infra up still boots stock Amazon Linux 2023 and installs the packages. A newer image does not replace a server that is already up. SSH to the server is still `ssh ec2-user@10.8.0.1` from a tunnel client named in `access.yaml`.

## Certificates and trust

Each client has its own private key and its own certificate, signed by one CA. There is no shared client certificate and no username or password.

- The server sets `remote-cert-tls client` and `verify-client-cert require`, so a client certificate must carry the clientAuth extended key usage.
- `duplicate-cn` is not set. A second connection that presents the same certificate is rejected.
- Clients set `remote-cert-tls server` and `verify-x509-name openvpn-server name`, so they accept only a server certificate with the serverAuth extended key usage and common name `openvpn-server`.
- Control-channel packets are wrapped with `tls-crypt`. Data ciphers are `AES-256-GCM` and `CHACHA20-POLY1305`. The TLS floor is 1.2 (1.3 is allowed when both sides negotiate it). The HMAC is SHA256. There is no `comp-lzo` and no `auth-user-pass`.
- A CRL is published in SSM and installed on the server. Revoking one client puts only that certificate on the CRL. The other clients keep working. The revoked name keeps its static address reserved.
- `tls-crypt-v2` per client is not used. The certificate already identifies the client, and the CRL already revokes it. A second per-client key would be another secret in every profile and would not replace the CRL. The shared `tls-crypt` key only hides the handshake. A leaked profile is stopped by revoking that client's certificate.

The CA lasts 10 years. Server and client certificates last 5 years. There is no rotation workflow. `init` refuses to run again once a CA exists, so a later apply cannot replace the keys under existing profiles.

## Layout

| Stack | State | Survives teardown |
| --- | --- | --- |
| `infra/bootstrap` | Local file on the machine that applied it | Yes. State bucket, deploy role, monthly budget, Elastic IP. It looks up GoNetLogo's existing DNS zone and does not create one |
| `infra/vpn` | S3 bucket from bootstrap, locked with an S3 lockfile (`use_lockfile`, no DynamoDB) | No. Security group, instance in the default VPC, the Elastic IP association, A record, log group. The GoNetLogo app stack owns the peering and its routes |
| `infra/gpu` | Same bucket, key `gpu/terraform.tfstate`, same lockfile | No. One GPU instance, its security group, and its role. No Elastic IP. A model volume stays only when `retain_model_cache` is true |

The PKI is not in either state. `scripts/openvpn-client.sh` stores it in SSM Parameter Store as Standard SecureString parameters (the free tier). Secrets Manager would be about $0.40 per secret per month, and a client needs several secrets. Standard parameters are limited to 4096 bytes, which covers these EC certificates, the tls-crypt key, and a CRL for a small number of clients.

| Parameter | Who can read it |
| --- | --- |
| `/openvpn/pki/*` (CA certificate, server certificate and key, tls-crypt key, CRL) | Deploy role and the instance |
| `/openvpn/clients/<name>/ip` and `status` | Deploy role and the instance |
| `/openvpn/secrets/*` (CA key, CA database, client certificate, client key) | Deploy role only |

The instance never receives a client private key or the CA key. It writes a `client-config-dir` file per active client (`ifconfig-push`) and re-reads SSM about once a minute. A new client is usable on the next sync without replacing the instance. A changed CRL restarts OpenVPN so a client that is already connected is dropped and cannot reconnect.

Traffic between VPN clients, and from clients into the peered VPC, is forwarded by the kernel. `infra/vpn/access.yaml` is the allowlist. There is no `client-to-client` directive, so OpenVPN does not bypass that firewall. Allowed traffic into `10.20.0.0/16` is masqueraded to the instance's address in the default VPC. Nothing else is masqueraded, and there is no NAT gateway. The server does not push a default route.

## Address plan

| Address | Use |
| --- | --- |
| `10.8.0.0/24` | Tunnel. Pushed to clients. Not a default route |
| `10.8.0.1` | The server |
| `10.8.0.10`–`10.8.0.199` | Static clients (`ifconfig-push`). Taken: `windows-pc` `.10`, `linux-box` `.11`, `mac-mini` `.12`, `desktop-crnncuc` `.13`, `gpu-server` `.14`, `mac-mini-m5` `.15` |
| `10.8.0.200`–`10.8.0.249` | Dynamic fallback only, if a certificate connects before its CCD file exists |
| `172.31.0.0/16` | Account default VPC `vpc-02297ce9cfb0e105d`. The instance lives in the `us-west-2a` subnet. This stack does not create the VPC. Clients are not given a route to it |
| `10.20.0.0/16` | GoNetLogo VPC CIDR. Pushed to clients when `peer_gonetlogo` is true, whether or not that VPC is up. The GoNetLogo stack owns the peering. Does not overlap the default VPC or the tunnel |
| `vpn.app.sapienexmachina.si` | Server name in the existing zone `app.sapienexmachina.si`. The A record's TTL is 60 seconds and it points at the Elastic IP |

The home LAN must not be `10.8.0.0/24`. If it is, change `vpn_cidr` in `infra/vpn/variables.tf` and `VPN_PREFIX` in `scripts/openvpn-client.sh` together, and do that before you add a client. The script is the piece that picks static addresses.

Who may send UDP 1194 is `allowed_cidrs`, and on Infra up that value comes from the `VPN_ALLOWED_CIDRS` repository variable. The details are under Allowlists. This stack does not add IPv6 rules.

Profiles say `remote vpn.app.sapienexmachina.si 1194 udp` and `resolv-retry infinite`. They do not contain the public address, so attaching the Elastic IP or replacing the instance does not require a new `.ovpn`. The server config does not bind a public address either. GoDaddy is not edited. The zone already exists for GoNetLogo.

## Cost

List-price sketch for `us-west-2`, 730 hours in a month. Not a bill.

**Torn down** (bootstrap left in place, including the Elastic IP, PKI sitting in SSM): about **$3.60 a month**. The GPU stack is not in this figure. Off, with no retained model volume, it adds nothing. Its price is under GPU model server.

The Elastic IP is the charge. A public IPv4 is about $0.005 per hour, about $3.60 a month, whether or not an instance is attached. Infra down leaves the allocation in place so the address does not change. Releasing it, which is a separate bootstrap destroy described under Full teardown, drops that charge to zero. There is no hosted zone in this repo. The name `vpn.app.sapienexmachina.si` is one A record in the zone GoNetLogo already pays for (`app.sapienexmachina.si`, about $0.50 a month on that other stack). S3 state and SSM standard parameters are cents or free. The budget, if it is one of the account's first two, is free.

**Running** (`t4g.micro`, the default): about **$11 a month**.

| Piece | About |
| --- | --- |
| `t4g.micro`, $0.0084 per hour | $6.13 |
| Public IPv4, the Elastic IP, $0.005 per hour, about $3.60 a month | $3.60 |
| 8 GB gp3 root volume | $0.64 |
| Up to three base-image snapshots | under $1 |
| CloudWatch logs at this size, data transfer for API calls, the A record queries | well under $1 |

While the server is running, the Elastic IP replaces the address the subnet would have assigned. It is one public IPv4, not a second one. The same $0.005 per hour continues after Infra down until you release the allocation. Clients keep using the DNS name. A rebuild does not change that address.

The instance uses the existing default VPC, so there is no second VPC and no NAT gateway. The GoNetLogo app stack owns the peering. Peering has no hourly charge. Traffic that stays in one availability zone is free. Traffic that crosses availability zones over the peering connection is about $0.01 per GB each way.

`t4g.nano` is about $3 less and is still an accepted `instance_type`, but package installs on 512 MB are why the default moved to `t4g.micro`. Data transfer out to the internet is extra if the API responses are large. The free-tier allowance, if the account still has it, covers the small calls. Split tunnel keeps ordinary browsing off this path.

The first two AWS Budgets in an account are free. GoNetLogo already has one (`gonetlogo-monthly`). This stack adds `openvpn-monthly` at $15 of usage, credits ignored, so the mail still arrives while credits pay the bill and a running `t4g.micro` does not trip it by itself. A third budget in the account is about $0.10 a day. AWS sends a confirmation link to `budget_email` before any alert. Open that link. If bootstrap was already applied at the old $10 limit, the next bootstrap apply raises it to $15.

## One-time bootstrap

From a shell whose AWS credentials are an administrator in account `457504029722`:

```bash
cd infra/bootstrap
tofu init
tofu apply
```

Keep `terraform.tfstate` from that directory somewhere private. It is gitignored. It is the record of the bucket, the role, the budget, and the Elastic IP. Do not delete it.

That apply allocates the Elastic IP and writes its allocation id to the SSM parameter `/openvpn/network/eip-allocation-id`. The address is tagged `project=openvpn` and `Name=openvpn`, and the provider also tags it `Project=openvpn`. It also creates the `openvpn-ami-builder` instance profile and lets the deploy role build and deregister images. If bootstrap was already applied, run the same `tofu apply` again from this directory. It adds whatever is missing. It does not replace the VPN instance. Infra up is what attaches the address, and it fails with a clear message until the Elastic IP parameter exists.

Build the base image after that apply, and before the next Infra up if you want that boot to skip `dnf`:

Actions → **Build AMI** → Run workflow.

The same workflow runs on the first day of each month at 16:00 UTC. It uses the `production` environment, so a required reviewer still has to approve the monthly run. The builder is a temporary `t4g.small` in the default VPC, with a public address. Packer creates a temporary key and a temporary security group that allows TCP 22 only from the GitHub runner's public address, connects over SSH, then deletes the key and the group. Nothing in the VPC keeps port 22 open. The builder role has no AWS permissions. The image is tagged `project=openvpn` and `Name=openvpn-base-<UTC date and time>`, for example `openvpn-base-20261128-2114`. The workflow then deregisters older `openvpn-base-*` images and their snapshots, and keeps the newest 3. Nothing in the image is a certificate, a client key, or an SSH authorized key. Do not turn on `PACKER_LOG`. Packer's debug log can print the temporary key it uses for that one build. The log does print the runner's public address, which is not a secret.

```bash
tofu output -raw eip_public_ip
tofu output -raw eip_allocation_id
```

```bash
tofu output -raw deploy_role_arn
```

GoNetLogo's bootstrap must already have created the public zone `app.sapienexmachina.si`. This stack looks that zone up and does not create one. There is no GoDaddy change.

Bootstrap does not create a GitHub OIDC provider. The account already has `arn:aws:iam::457504029722:oidc-provider/token.actions.githubusercontent.com` from GoNetLogo. This stack reads it with a data source. It does not modify `gonetlogo-*` or `sapienexmachina-*` resources, and it does not modify the hosted zone. The deploy role may change only the A record `vpn.app.sapienexmachina.si`.

Accept the budget confirmation mail (`jphelps@iaip.com` unless you changed `budget_email` in `infra/bootstrap/variables.tf` before the apply).

### GitHub

Repository **variable** (Settings → Secrets and variables → Actions → Variables), not a secret:

| Name | Value |
| --- | --- |
| `AWS_DEPLOY_ROLE_ARN` | `deploy_role_arn` from the bootstrap output |

Environment name: `production`. The role trusts only these subjects:

- `repo:razrman/openvpn-infra:environment:production`
- `repo:razrman@1226040/openvpn-infra@1473411194:environment:production`

This repository was created on 2026-11-26. Repositories created after 2026-07-15 put the owner id and the repository id in the OIDC subject, which is what GoNetLogo already ran into. The legacy string is what a workflow would have sent before that change, and it does not match tokens this repository issues. Both strings are this repository and this environment only. `github_subjects` in `infra/bootstrap/variables.tf` is the list to edit if a failed assume-role shows a different subject. Re-apply bootstrap after changing it.

On the environment:

- Add a required reviewer.
- Allow deployment from the branches you open pull requests from and from `main`. "All branches" plus the required reviewer lets pull-request plans, Infra up, Infra down, and VPN client all assume the role. The reviewer is the gate. A run that fails immediately with an environment protection error is missing the branch on that list, or nobody approved it.

No other repository variables or secrets are required. Workflows assume the role with GitHub's OIDC token. There is no long-lived AWS key in the repository.

## PKI, then the first client profiles

Still on the administrator shell (Linux or macOS, with `bash`, `openssl`, `python3`, and AWS CLI v2). This is not run on the Windows PC. The script refuses `bash -x`.

```bash
./scripts/openvpn-client.sh init
./scripts/openvpn-client.sh add windows-pc --ip 10.8.0.10
./scripts/openvpn-client.sh add linux-box --ip 10.8.0.11
./scripts/openvpn-client.sh show windows-pc
./scripts/openvpn-client.sh show linux-box
./scripts/openvpn-client.sh list
```

`show` writes `clients/<name>.ovpn` mode `600` and prints the path, the VPN address, and `vpn.app.sapienexmachina.si`. It does not print the file. The profile's `remote` line is `remote vpn.app.sapienexmachina.si 1194 udp`, with `resolv-retry infinite`. Copy `clients/windows-pc.ovpn` onto the Windows PC and `clients/linux-box.ovpn` onto the Linux machine (a USB drive, or a machine you already control). Do not commit them. You can generate the files before the server is up. They connect once Infra up has written the A record.

`init` runs only from that shell, so the CA key is generated there and uploaded. `add` and `revoke` can also be run from Actions → **VPN client**, which uses the deploy role and does not print or upload a profile. Download is always `show` on the admin shell.

Names match `^[a-z][a-z0-9-]{0,31}$`. Examples for later: `mac-mini`, `linux-desk`. Each name gets a new key and a new certificate. Revoke puts that certificate on the CRL, deletes the private key, and keeps the static address reserved for the name. `add` of a revoked name issues a new certificate and reuses the address unless you pass `--ip`.

A run holds `/openvpn/secrets/lock` and releases it on exit. A lock older than 15 minutes is treated as abandoned.

## Bring the server up

After the CA exists (clients can be added before or after the instance):

Actions → **Infra up** → Run workflow.

Or, with the deploy role or an administrator:

```bash
cd infra/vpn
tofu init
tofu apply
```

That creates the security group, a `t4g.micro` Amazon Linux 2023 instance in the default VPC's `us-west-2a` subnet, attaches the Elastic IP from bootstrap, writes the A record `vpn.app.sapienexmachina.si` at that address, and creates the log group `/openvpn/server`. It does not create the peering or its routes. The instance boots the newest `openvpn-base` image tagged `project=openvpn`. If none is registered, it boots the current stock Amazon Linux 2023 arm64 image. User-data installs `python3`, `openvpn`, `iptables-nft`, and the CloudWatch agent only when they are missing, then pulls the PKI from SSM and starts OpenVPN. UDP 1194 is open to `allowed_cidrs`. Port 22 is not open. OpenVPN listens on every address, so the association does not require a config change. Destroy deletes the record and detaches the Elastic IP. It does not release the address, it does not delete the peering, and it does not deregister the base image.

The instance's `ami` is ignored after create. A later Build AMI, including the monthly one, does not replace a server that is already running, and it does not show up as an instance replacement on the next plan. `tofu output ami_id` still reports the image a new instance would use. To boot that newer image, run Infra down and then Infra up, or change user-data, which replaces the instance. The first Infra up after this user-data change does replace the instance once, and that new instance is a `t4g.micro`. Build the image first if that boot should skip `dnf`.

The first apply after the Elastic IP exists changes the current instance's public address once, from the subnet-assigned address to the Elastic IP, and updates the A record in the same run. Later applies keep the same address, including when user-data replaces the instance: the association moves to the new instance and the DNS name does not change. Clients keep the same profile. Adding a client does not replace the instance. After an address change, resolvers may keep the old address for up to the 60 second TTL.

User-data creates a 1 GB swap file when the image does not already have one. The base image includes that file.

### Session Manager

There is no SSH key and no security-group rule for port 22. From the admin shell, after Infra up:

```bash
cd infra/vpn
aws ssm start-session --target "$(tofu output -raw instance_id)"
```

On the instance, `sudo journalctl -u openvpn-server@server` and `sudo tail -n 200 /var/log/cloud-init-output.log`. If user-data failed because `init` had not been run, run `init`, then either replace the instance or start `/usr/local/sbin/openvpn-sync` and `openvpn-server@server` from that session.

## Allowlists

Two lists. They are not the same thing.

### Who can open UDP 1194

`allowed_cidrs` is the only internet allowlist. The security group uses it and nothing else does. TLS and tls-crypt still authenticate the session. This is an extra cut in front of that.

Infra up and Infra plan read the repository variable `VPN_ALLOWED_CIDRS` (Settings → Secrets and variables → Actions → Variables). It is not a secret. Leave it unset and the workflows use `0.0.0.0/0`. Set it to a comma-separated list or a JSON list:

```text
203.0.113.10/32, 198.51.100.0/24
```

```text
["203.0.113.10/32", "198.51.100.0/24"]
```

A bad entry fails the workflow before OpenTofu runs, with the CIDR and the reason. A bare address such as `203.0.113.10` is taken as a `/32`. Host bits are rejected (`203.0.113.10/24` is not the network address; use `203.0.113.0/24`). IPv6 is rejected. An empty list is rejected. A local `tofu apply` that does not set `TF_VAR_allowed_cidrs` uses the default `0.0.0.0/0` and will reopen the port. Use the workflow, or export the same JSON list.

Find the address you are connecting from:

```bash
curl -4 -fsS https://checkip.amazonaws.com
```

On Windows:

```powershell
(Invoke-RestMethod https://checkip.amazonaws.com).Trim()
```

That address is a `/32` only until the ISP or the cloud egress changes it. A residential address often changes. A phone on another network, or a laptop on hotel wifi, is locked out until its prefix is on the list. The remote Linux box leaves through whatever address its cloud provider uses that day, which may be a shared pool rather than one stable host, so put every prefix it might use. Several CIDRs are the normal case. Changing the variable and running Infra up updates the security group in place. It does not replace the instance.

### Who can talk inside the tunnel

`infra/vpn/access.yaml` names the new connections that may be forwarded. Return traffic and an ICMP echo in that same direction are added for each rule. Everything else is dropped, including the dynamic pool `10.8.0.200`–`10.8.0.249`. There is no rule from `windows-pc` or `mac-mini` to `linux-box`, so that direction does not exist. `any-client` means every active static client. `gonetlogo` means `10.20.0.0/16`.

Names are resolved from the SSM address book when `openvpn-sync` runs. A rule that names a client who has not been added yet is skipped until that client exists, then the next sync installs it. Sync rebuilds the chain in one step and accepts flows that are already established, so an update does not cut an open session. A session that the new list would refuse dies when it ends, and the next attempt is dropped. Drops are logged at about six a minute with the prefix `openvpn-drop:` and shipped to the `/openvpn/server` log group.

To let `linux-box` reach a new client on port 1337, add the client, give it a static address, and add a rule:

```yaml
  - from: linux-box
    to: mac-mini
    proto: tcp
    port: 1337
```

Editing `access.yaml` changes user-data. The next Infra up replaces the instance. Reconnect afterwards. Adding only a client, without a new rule, does not replace the instance. The next sync picks up the new address for rules that already name it.

`to: vpn-server` is the tunnel address `10.8.0.1`, which is input to the server rather than a forwarded packet. Those rules allow TCP 22 on `tun0` only. The current list is `desktop-crnncuc` (`10.8.0.13`) and `linux-box` (`10.8.0.11`). Other clients, including the dynamic pool, are dropped and logged the same way as other denied forwards.

`mac-mini-m5` (`10.8.0.15`) accepts TCP 1337 from `linux-box` only. That is the Jan.ai local API on that machine.

`gpu-server` (`10.8.0.14`) accepts TCP 1337 from `linux-box`, `windows-pc`, `mac-mini`, and `desktop-crnncuc`, and TCP 22 from `linux-box` and `desktop-crnncuc`. Editing `access.yaml` still replaces the VPN instance on the next Infra up. The GPU stack does not push those rules itself.

### SSH to the server

The account is `ec2-user`, the Amazon Linux default. From a connected client that the allowlist names:

```bash
ssh ec2-user@10.8.0.1
```

Set the repository variable `VPN_SSH_AUTHORIZED_KEYS` (Settings → Secrets and variables → Actions → Variables, not a secret) to one or more OpenSSH public keys, one per line. A private key is rejected. Then run Infra up. The next boot writes them to `/home/ec2-user/.ssh/authorized_keys` (`0700` on the directory, `0600` on the file). sshd allows public keys only, refuses passwords and root login, and listens only on `10.8.0.1` after the tunnel is up. The security group still has no TCP 22 rule, so the public address never accepts SSH.

Add John's PC as its own client before that SSH rule can match. On the administrator shell:

```bash
./scripts/openvpn-client.sh add desktop-crnncuc --ip 10.8.0.13
./scripts/openvpn-client.sh show desktop-crnncuc
```

Import that profile on the Windows PC. `linux-box` is already `10.8.0.11` if you followed the earlier example. Leave `VPN_SSH_AUTHORIZED_KEYS` empty and this stack does not install a key and does not change sshd.

## Reaching GoNetLogo

The GoNetLogo app stack (`razrman/GoNetLogo`, `infra/app`) owns the VPC peering and the routes on both sides. This stack does not create or destroy that peering. GoNetLogo's Infra down deletes the peering before it deletes its VPC. This stack's Infra down leaves the peering and those routes alone.

`peer_gonetlogo` defaults to true. It pushes `gonetlogo_cidr` (`10.20.0.0/16`) to VPN clients and masquerades that CIDR to the instance address in the default VPC. The push does not depend on the GoNetLogo VPC existing right now. The peering comes and goes with the GoNetLogo stack. Set `peer_gonetlogo` to false to stop the push and the masquerade. The pushed route is not a default route, so home internet is unaffected.

GoNetLogo adds `10.20.0.0/16` on the default VPC main route table, which the instance subnet uses, and adds `172.31.0.0/16` on its own route tables. This stack's security group still allows egress to those private addresses. While the peering is down, clients still have the `10.20.0.0/16` route and that traffic is dropped. Bringing GoNetLogo up does not change this server's user-data, so the instance is not replaced. Reconnect a client that connected before the route was pushed.

The first apply after this change forgets `aws_vpc_peering_connection.gonetlogo`, `aws_route.to_gonetlogo`, and `aws_route.gonetlogo_return`. Those `removed` blocks set `destroy = false`. The peering was already deleted by hand. The apply drops the addresses from state and does not call the EC2 delete APIs, so it will not remove a route GoNetLogo created for the same destination.

The instance masquerades client traffic into the peered VPC, so GoNetLogo sees the default VPC CIDR `172.31.0.0/16`, not `10.8.0.0/24`. GoNetLogo cannot open a connection to a VPN client address. Source/destination check on the instance stays enabled.

GoNetLogo's task security group `gonetlogo-task` allows TCP 8080 only from `gonetlogo-alb`. This repo does not change that group. Until GoNetLogo allows TCP 8080 from `172.31.0.0/16`, a client can route to a task and still get no answer. Do not open 8080 to `0.0.0.0/0`, and do not use `10.8.0.0/24` as the source, because the packets are masqueraded. Any other private service in that VPC needs the same kind of rule for the port you want. The public load balancer is a separate path and does not use the peering.

After that rule exists, from the Linux client, with both tunnels up and a task running:

```bash
curl -sS --max-time 10 http://<task-private-ip>:8080/healthz
```

The task address is in `10.20.0.0/24` or `10.20.1.0/24` and changes when the task is replaced. The ECS console, or `aws ecs describe-tasks` on cluster `gonetlogo`, shows the current one.

## Windows 11

The PC is native Windows 11. Copy `windows-pc.ovpn` onto it and import that file. Do not reuse another machine's profile.

**OpenVPN Connect:** Import Profile → File, then connect. The profile asks Connect to check the server name and to route only what the server pushes.

**OpenVPN GUI** (community edition, from openvpn.net): put the file in `C:\Users\<you>\OpenVPN\config\` or `C:\Program Files\OpenVPN\config\`. The GUI may need to be run as administrator the first time so it can install the pushed routes (`10.8.0.0/24` and, when `peer_gonetlogo` is true, `10.20.0.0/16`).

The VPN address is the static one from `add` (`10.8.0.10` if you followed the example). Confirm in PowerShell:

```powershell
Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -like '10.8.0.*' } | Select-Object IPAddress, InterfaceAlias
```

Split tunnel check. The first hop should be the VPN adapter. The second should be the home adapter, not the VPN:

```powershell
Find-NetRoute -RemoteIPAddress 10.8.0.1 | Select-Object -First 1 IPAddress, InterfaceAlias
Find-NetRoute -RemoteIPAddress 1.1.1.1 | Select-Object -First 1 IPAddress, InterfaceAlias
```

### Jan, and the firewall

Jan's Local API Server has to accept connections on the VPN adapter. A bind address of `127.0.0.1` is invisible to the Linux client. Set the server to listen on `0.0.0.0` (every interface, including the home LAN) or on the VPN address only (`10.8.0.10`), port 1337.

The VPN adapter is often classified as a public network. Allow inbound TCP 1337 from the tunnel on every profile. In an elevated PowerShell:

```powershell
New-NetFirewallRule -DisplayName "Jan API from VPN" -Direction Inbound -Action Allow -Protocol TCP -LocalPort 1337 -RemoteAddress 10.8.0.0/24 -Profile Any
```

Check what is actually listening:

```powershell
Get-NetTCPConnection -LocalPort 1337 -State Listen | Select-Object LocalAddress, LocalPort
```

`LocalAddress` should be `0.0.0.0` or `10.8.0.10`. If the only row is `127.0.0.1`, the Linux client cannot connect. Outbound UDP 1194 from the PC is allowed by default. The rule above is the inbound one that matters.

## Linux client

On the remote Linux machine:

```bash
sudo apt-get install -y openvpn
sudo openvpn --config linux-box.ovpn
```

Leave that process running. In another shell, with both this machine and the Windows PC connected:

```bash
ip -4 addr show tun0
ping -c 3 10.8.0.10
curl -sS --max-time 10 http://10.8.0.10:1337/v1/models
```

Use the Windows PC's VPN address, not the Linux machine's own. A JSON model list means Jan answered. `Connection refused` means the PC was reached and nothing is listening on that address. A timeout means the firewall dropped it, the PC's tunnel is down, or Jan is still bound to localhost.

`ping` can fail when Windows firewall blocks ICMP even though TCP 1337 is allowed. Trust the curl result.

## Later clients

A Mac mini and other Linux machines join the same way. Each one gets its own name, certificate, and address:

```bash
./scripts/openvpn-client.sh add mac-mini --ip 10.8.0.12
./scripts/openvpn-client.sh show mac-mini
```

On the Mac, import the profile with OpenVPN Connect. On another Linux machine, use the same `openvpn --config` command as above. Do not copy `windows-pc.ovpn` or `linux-box.ovpn` onto them. The server rejects a second session that presents a certificate already in use, and you would have to revoke the original to cut off a copy.

## Tear the server down

Actions → **Infra down** → type `destroy` in the confirm box.

Or:

```bash
cd infra/vpn
tofu destroy
```

One destroy removes the security group, the instance, the root volume, the Elastic IP association, the A record, and the log group. It does not delete the peering or the routes the GoNetLogo stack added, the default VPC, any other route in that VPC, the hosted zone, or the Elastic IP. The instance has no deletion protection. The security group waits up to 20 minutes for the network interface to release. The public IPv4 keeps billing at about $0.005 per hour until you release it.

Left in place: the state bucket and the vpn state file, the deploy role, the budget, the Elastic IP, every SSM parameter under `/openvpn`, and GoNetLogo's zone. Client profiles do not change. The next Infra up builds a new instance, attaches the same Elastic IP, writes the A record at that same address, and pulls the same PKI.

## Full teardown

Destroy the GPU stack first, then the vpn stack. GPU Infra down with `GPU_RETAIN_MODEL_CACHE` not set to `true` also deletes a retained model volume. The vpn destroy removes the A record while the role can still change it, and detaches the Elastic IP before bootstrap tries to release it. The parameter delete below includes `/openvpn/gpu/jan-api-key`. The vpn state lives in the bucket bootstrap owns. Bootstrap does not delete `app.sapienexmachina.si`. Destroying bootstrap releases the Elastic IP. That is the step that changes the public address. A later bootstrap apply allocates a new one.

```bash
cd infra/vpn
tofu destroy

aws ssm get-parameters-by-path --path /openvpn --recursive --region us-west-2 \
  --query 'Parameters[].Name' --output text \
  | tr '\t' '\n' \
  | while IFS= read -r name; do
      [ -n "$name" ] || continue
      aws ssm delete-parameter --region us-west-2 --name "$name"
    done

BUCKET=openvpn-tfstate-457504029722
aws s3api list-object-versions --bucket "$BUCKET" --output json \
  | jq -r '.Versions[]?, .DeleteMarkers[]? | [.Key, .VersionId] | @tsv' \
  | while IFS="$(printf '\t')" read -r key version; do
      aws s3api delete-object --bucket "$BUCKET" --key "$key" --version-id "$version"
    done

cd ../bootstrap
tofu destroy
```

The `get-parameters-by-path` query asks for names only. Delete the local `clients/*.ovpn` files as well. They will not work after the CA is gone, and they still contain private keys. This does not delete the GitHub OIDC provider. GoNetLogo still uses it.

### Release the address only

Infra down leaves the Elastic IP allocated, which is what keeps the address stable, and it keeps costing about $0.005 per hour. To release that address and keep the bucket, the role, and the budget, run Infra down first and then, from the administrator shell:

```bash
cd infra/bootstrap
tofu destroy -target=aws_ssm_parameter.eip_allocation_id -target=aws_eip.vpn
```

The parameter has to go too. It holds the allocation id. The next `tofu apply` in `infra/bootstrap` allocates a different address, and the next Infra up attaches that new one. Do this only when the address should change. The deploy role cannot release the address.

## GPU model server

A separate stack, `infra/gpu`, launches one `g6e.2xlarge` (1x L40S 48 GB, 8 vCPU, 64 GB RAM) in the same default VPC and the `us-west-2a` subnet. It joins the tunnel as its own client, `gpu-server` at `10.8.0.14`, and serves an OpenAI-compatible `/v1` on TCP 1337 bound to that address. The instance is spot only: one-time, terminate on interruption, maximum price $1.00 per hour. The plan refuses any other market type. The spot quota in this account is 8 vCPU, which this uses fully, so never launch a second one.

**GPU Infra up** and **GPU Infra down** are their own workflow_dispatch workflows. They do not apply or destroy `infra/vpn`, and they do not share its concurrency group. GPU Infra up exits immediately if the VPN instance is not running. It still does not install `access.yaml`. That file is on the VPN server, so Infra up has to run after this change or the new rules are not there.

There is no Elastic IP. The instance gets a subnet public address so it can reach SSM, apt, GitHub, and Hugging Face, and that address is released when the instance terminates. The API is not on the public address. The security group has no ingress. Clients reach `10.8.0.14` through the tunnel.

The instance dials the VPN server's current private address, not the public name. Its own public address changes on every launch, so `allowed_cidrs` cannot name it. Infra up adds UDP 1194 from `172.31.0.0/16` on the VPN security group for that path. A certificate is still required. The GPU role can describe instances so a replaced VPN server is picked up without a new GPU launch. It cannot read the CA key or any other client's key.

### What serves the API

Jan's desktop Local API Server is the thing John's other machines already call: OpenAI-compatible `/v1`, port 1337, bearer token. Jan's CLI (`jan serve`, since 0.7.8) can serve a model from a terminal, and it was not used here. The documented way to install that CLI is to launch the desktop app once. Since Jan 0.8.0 the CLI accepts `--n-gpu-layers` and then ignores it; GPU offload comes from a preset the desktop app writes. `--api-key` puts the bearer token on the process command line. The documented bind is localhost.

This stack runs `llama-server` from llama.cpp build `b12977`, the CUDA 12.8 Ubuntu binary, which is the engine Jan uses under that API. `libggml-cuda.so` is built with an `$ORIGIN` runpath and needs `libcudart.so.12`, `libcublas.so.12`, and `libcublasLt.so.12` in the same directory. Those three files are not in the binary archive. Boot installs them from the matching `cudart-llama` archive. Without them the process still answers `/health` and runs the model on CPU. Boot refuses to start the service unless `llama-server --list-devices` names a CUDA device. The unit is:

- `--host 10.8.0.14 --port 1337`
- `--api-key-file` so the bearer token is not a process argument
- `--n-gpu-layers all` and `--flash-attn on` so the L40S does the work. A quantized V cache in b12977 requires flash attention, and the unit turns it on.
- `--no-webui` so port 1337 is the API only
- `--parallel 8` and `--cont-batching`, so eight requests share one decode batch. In b12977 continuous batching is already the default. The unit passes the flag.
- `--no-kv-unified` and `--ctx-size 131072`. With the cache split, b12977 sets each slot to `n_ctx / n_parallel` and pads that share up to a multiple of 256. 131072 / 8 = 16384, which is already a multiple of 256, so the pool stays 131072. An explicit `--parallel` leaves the cache split. `--no-kv-unified` keeps that split.
- `--cache-type-k q8_0` and `--cache-type-v q8_0`
- Thread count is b12977's physical-core default. This instance is 8 vCPU, 4 cores, and 2 threads per core, so that default is 4. The unit leaves it unset. The L40S does the matrix work, and the sibling threads stay available for the tunnel and the watchdog.

The default model is Qwen2.5-Coder-32B-Instruct at Q5_K_M, one file from the official `Qwen/Qwen2.5-Coder-32B-Instruct-GGUF` repository: `qwen2.5-coder-32b-instruct-q5_k_m.gguf`, 23,262,156,992 bytes. `GPU_MODEL_URL` still replaces the URL. The id clients send is `qwen2.5-coder-32b-instruct` unless `model_alias` is changed.

The GGUF header is architecture `qwen2`, 64 layers, hidden size 5120, 40 query heads, and 8 KV heads. The K and V weight tensors are 1024 wide, 8 × 128, the same KV shape as Qwen2.5-32B. An f16 cache is 256 KiB per token. q8_0 stores 32 values in 34 bytes, 136 KiB per token. Head size 128 divides the q8_0 block of 32, which b12977 checks before it accepts the type.

The previous one-slot pool was 16384 tokens of f16, 4.0 GiB. The running process on the L40S was about 26.5 GB, which lines up with the 21.7 GiB file, that 4.0 GiB cache, and a CUDA workspace under 1 GiB. Eight slots of 16384 is 131072 tokens. f16 for that pool is 32 GiB, about 54 GiB with the weights, past the 46 GB the L40S can use. q8_0 for the same pool is 17.0 GiB. With the weights and the same workspace the total is about 39.5 GiB. `GPU_N_CTX=65536` is the smaller pool, 8192 per slot, when a boot needs more spare memory.

The GGUF records `qwen2.context_length` 131072. The model card's trained window without YaRN is 32768, and this stack does not set YaRN. The variables refuse a per-slot context above 32768. The long prompt from the benchmark, about 2600 tokens plus about 250 generated, fits in the default 16384.

The image is the current AWS Deep Learning Base OSS Nvidia Driver GPU AMI (Ubuntu 24.04), x86_64, looked up with a data source. It already has the NVIDIA driver (`libcuda.so.1`) and it supports G6e. The CUDA runtime the binary loads is the one shipped next to it, not whichever toolkit directory the AMI happens to symlink as `/usr/local/cuda`. Ubuntu 24.04 is the glibc that binary needs. There is no Packer image. Baking the model into an AMI would keep a large snapshot on the bill while the GPU is off, and the model URL is a variable. The optional model volume is how a second boot skips the download. The account name on the image is `ubuntu`.

### Grok Bot

There is no documented headless installer that registers a Linux machine with Grok Bot. The published install is the desktop app (`.deb`, `.rpm`, or AppImage) and sign-in is the Cursor account in that app. See the [download page](https://cursor.com/download/bot), [Get started](https://docs.x.ai/grok-bot/get-started), and [Deploy Grok Bot](https://docs.x.ai/grok-bot/deployment). This stack does not download an installer and does not invent one.

After the tunnel and the SSH rules are in place, from `linux-box` (`10.8.0.11`) or `desktop-crnncuc` (`10.8.0.13`):

```bash
ssh ubuntu@10.8.0.14
```

That session is the manual step: install the official Linux package, then sign in. The same `VPN_SSH_AUTHORIZED_KEYS` public keys used for `ec2-user` on the VPN server are installed for `ubuntu` here. An empty variable leaves sshd unchanged. The organization SCP denies Session Manager, so this box is reached over the tunnel. An SSH session on port 22 counts as activity for the idle shutdown. A call to port 1337 does too.

`access.yaml` allows TCP 1337 from `linux-box`, `windows-pc`, `mac-mini`, and `desktop-crnncuc`, and TCP 22 from `linux-box` and `desktop-crnncuc` only.

### Cost

us-west-2 list prices. Not a bill. `g6e.2xlarge` spot in `us-west-2a` was about $0.59 per hour on 2026-12-06, and about $0.59 to $0.66 through that week. The bid cap is $1.00.

| State | About |
| --- | --- |
| Off, no model volume | $0. No Elastic IP, and the root disk is deleted with the instance |
| Off, 100 GB model volume retained | $8 a month (gp3 at $0.08 per GB-month) |
| Running | about $0.62 an hour: instance about $0.59, public IPv4 $0.005, 200 GB gp3 about $0.022 |
| Default safety net | at most about 8 hours, about $5, then the instance terminates |
| Left on all month, both limits disabled | about $450. The existing $15 budget alerts. Do not raise it to hide a forgotten GPU |

The spot bid stops at $1.00 per hour. Above that, the launch fails. Both the GPU and the VPN server are in `us-west-2a`, so tunnel traffic stays in one zone. The model download is inbound. A forgotten box is ended by two guest checks. The watchdog calls `TerminateInstances` on this instance. A spot instance will not accept a shutdown-behavior change, and a plain `shutdown -h` would stop the box and leave the root disk:

- `max_runtime_hours` (default 8, `GPU_MAX_RUNTIME_HOURS`) starts at boot, including the download. 0 disables it.
- `idle_shutdown_minutes` (default 60, `GPU_IDLE_SHUTDOWN_MINUTES`) starts once `/health` answers. Traffic on the tunnel to TCP 1337 or TCP 22, or an established session on those ports, resets it. 0 disables it. The max runtime still applies.

### After this change is merged

From an administrator shell, then the workflows, in this order:

```bash
cd infra/bootstrap
tofu init
tofu apply
```

That apply lets the deploy role create the `openvpn-gpu` role, and it grants `ec2:CancelSpotInstanceRequests` on the same EC2 statement as `TerminateInstances`. It does not replace the VPN instance. GPU Infra up fails on IAM until it has been run. GPU Infra down fails to cancel the spot request until it has been run.

Spot also needs the account's EC2 Spot service-linked role, which the deploy role is not allowed to create. It is created once per account and is free. From the same administrator shell:

```bash
aws iam get-role --role-name AWSServiceRoleForEC2Spot >/dev/null 2>&1 \
  || aws iam create-service-linked-role --aws-service-name spot.amazonaws.com
```

In account 457504029722 it was created on 2026-12-04.

Issue the client. The profile is not required on the GPU; the instance reads SSM. Do not commit a `.ovpn`.

```bash
./scripts/openvpn-client.sh add gpu-server --ip 10.8.0.14
```

Or Actions → **VPN client** → add, name `gpu-server`, ip `10.8.0.14`.

Actions → **Infra up**. `access.yaml` is in the VPN user-data, so this replaces the VPN instance. Reconnect clients afterward. The same apply opens UDP 1194 from the default VPC. GPU Infra up does not do either of those.

Optional repository variables (Settings → Secrets and variables → Actions → Variables, not secrets):

| Name | Default when unset |
| --- | --- |
| `GPU_RETAIN_MODEL_CACHE` | `false` |
| `GPU_MODEL_URL` | the Qwen2.5-Coder-32B Q5_K_M URL in `infra/gpu/variables.tf` |
| `GPU_N_PARALLEL` | `8` |
| `GPU_N_CTX` | `131072` |
| `GPU_MAX_RUNTIME_HOURS` | `8` |
| `GPU_IDLE_SHUTDOWN_MINUTES` | `60` |
| `GPU_SPOT_MAX_PRICE` | `1.00` |

`VPN_SSH_AUTHORIZED_KEYS` is the existing variable. Set it before GPU Infra up if you want SSH.

Actions → **GPU Infra up**. It checks that the VPN instance is running and that `gpu-server` is active, creates `/openvpn/gpu/jan-api-key` when that SecureString is missing, and does not print the value. The apply returns when the instance is running. The workflow then polls the serial console for `gpu: API is ready` and prints that line only. The model download and the load into the GPU happen in cloud-init after the instance is up. The first boot is the long one. The organization SCP denies Session Manager. Readiness is the tunnel.

From `linux-box`, `windows-pc`, `mac-mini`, or `desktop-crnncuc`, with the tunnel up:

```bash
curl -fsS --max-time 10 http://10.8.0.14:1337/health
```

`/health` does not need the bearer token. From `linux-box` or `desktop-crnncuc`:

```bash
ssh ubuntu@10.8.0.14
```

The boot script still reads the client certificate, the client key, and the API key from SSM Parameter Store. That is the Parameter Store API, which the instance role is allowed to call.

### Call the API

On the admin shell, write the key to a file and copy that file to a client the same way you copy a profile. Do not commit it, and do not paste it into Actions, a pull request, or chat.

```bash
umask 077
aws ssm get-parameter --region us-west-2 --name /openvpn/gpu/jan-api-key \
  --with-decryption --query Parameter.Value --output text > jan-api-key
```

From `linux-box`, `windows-pc`, `mac-mini`, or `desktop-crnncuc`, with the tunnel up:

```bash
curl -sS --max-time 30 http://10.8.0.14:1337/v1/models \
  -H "Authorization: Bearer $(cat jan-api-key)"
curl -sS --max-time 120 http://10.8.0.14:1337/v1/chat/completions \
  -H "Authorization: Bearer $(cat jan-api-key)" \
  -H "Content-Type: application/json" \
  -d '{"model":"qwen2.5-coder-32b-instruct","messages":[{"role":"user","content":"Say hello in one sentence."}]}'
```

A JSON model list means the API answered. `Connection refused` means the tunnel reached the box and nothing is listening yet (cloud-init is still downloading or loading). A timeout means the VPN firewall, the tunnel, or the idle shutdown.

### GPU Infra down

Actions → **GPU Infra down** → type `destroy`.

This does not stop the VPN server. It does not delete `/openvpn/gpu/jan-api-key` or the `gpu-server` certificate, so the next up keeps the same bearer token and the same client. With `GPU_RETAIN_MODEL_CACHE` unset or `false`, the model volume is deleted too. Set that variable to `true` before both up and down when the volume should survive. A spot interruption also deletes the root disk and leaves a retained volume billing until a down that does not keep it.

Changing the model URL, the slot count, the context pool, or the SSH keys changes user-data and replaces the instance on the next GPU Infra up. A newer Deep Learning AMI does not replace a box that is already running.

## Pull requests

A pull request that touches `infra/`, `scripts/`, or these workflows runs `tofu fmt -check` and `tofu validate` on the bootstrap, vpn, and gpu stacks, and runs `scripts/test-access.sh` and `scripts/test-gpu.sh`. The gpu stack is not planned in GitHub. A plan needs the GPU permissions from a bootstrap apply, and it would offer to create the instance. `tofu plan` for the vpn stack runs only when the pull request is from this repository and `AWS_DEPLOY_ROLE_ARN` is set. Forks, and this repository before the variable exists, skip the plan instead of failing. The plan job uses the production environment, so a required reviewer approves it before AWS is called. If you mark checks as required, require fmt and validate. The plan job is skipped until the variable exists, and a skipped required check can block a merge.

Bootstrap is not planned in GitHub. An empty local state on the runner would ask to create the bucket again. The plan looks up the default VPC, the existing hosted zone, and `/openvpn/network/eip-allocation-id`, so all three have to be there before a green plan. It does not look up the GoNetLogo VPC. A missing Elastic IP parameter fails the plan until bootstrap has been applied.

`scripts/test-pki.sh` runs the client script and the instance sync script against a fake AWS CLI. It checks that two clients get different keys, that the server config and the profile carry the TLS settings above, and that a revoke lands on the CRL.

## What the role can do

The deploy role's trust policy is `sts:AssumeRoleWithWebIdentity` for the two subjects above and audience `sts.amazonaws.com`. Its policies cover the state bucket, the `openvpn-instance` and `openvpn-gpu` roles and instance profiles (not its own trust policy), passing `openvpn-instance`, `openvpn-gpu`, and `openvpn-ami-builder` only to `ec2.amazonaws.com`, reading the `openvpn-ami-builder` instance profile, the security group and instance in us-west-2, associating and disassociating the Elastic IP, and building images. It can deregister an image and delete a snapshot only when that resource is tagged `project=openvpn`. The Build AMI workflow further limits itself to names starting with `openvpn-base-` and keeps the newest 3. The policy still lists creating and deleting a VPC peering connection and creating and deleting routes. The vpn stack no longer calls those actions. The GoNetLogo app stack owns the peering and its routes. It cannot create or delete a VPC, a subnet, an internet gateway, or a route table. It cannot allocate or release an Elastic IP. That stays on the administrator who applies bootstrap. In Route 53 it can call `ChangeResourceRecordSets` only on the existing `app.sapienexmachina.si` zone, and only when every name in the change is `vpn.app.sapienexmachina.si` and every type is `A`. It can read that zone's records so OpenTofu can refresh the one record. It cannot delete the zone or change `gonetlogo.app.sapienexmachina.si`. It can also read the public Amazon Linux AMI parameter and read and write SSM parameters under `/openvpn` (including `/openvpn/secrets`, because the client workflow writes keys, and `/openvpn/network/eip-allocation-id`, which bootstrap writes). KMS decrypt for parameters is limited to calls that SSM makes in this account. The image build can also use a key when EC2 calls KMS, and it can create a grant only for an AWS resource. A deny blocks IAM, S3, SSM, ECR, ECS, and log resources whose names start with `gonetlogo` or `sapienexmachina`, and blocks security-group edits and instance termination against resources tagged with those projects.

The VPN instance role is `AmazonSSMManagedInstanceCore` plus read of `/openvpn/pki/*` and `/openvpn/clients/*`, decrypt via SSM, and write to the one log group. It cannot read `/openvpn/secrets`. The deploy role can also create, delete, and pass `openvpn-gpu`. That instance role is separate. It can read the `gpu-server` certificate and key, the CA certificate, the tls-crypt key, and `/openvpn/gpu/jan-api-key`. It cannot read the CA key or another client's key. It does not attach `AmazonSSMManagedInstanceCore`. Parameter Store reads are the inline policy. The organization SCP denies Session Manager. It can terminate an instance only when that instance is tagged `Name=openvpn-gpu` and `Stack=gpu`. The watchdog uses that because a spot instance will not take a shutdown-behavior change. The deploy role can cancel spot instance requests in us-west-2, on the same statement and region condition as its other EC2 actions. GPU Infra down needs that to destroy the instance.

## Troubleshooting

- **AssumeRole failed.** The workflow job must set `environment: production`. Compare the subject in the error to `github_subjects`. The id form is the one this repository issues.
- **Plan failed on the hosted zone.** GoNetLogo's bootstrap has not created `app.sapienexmachina.si`, or this bootstrap has not been applied so the role can read it.
- **Plan failed on the default VPC.** `vpc-02297ce9cfb0e105d` is missing, or its CIDR is not `172.31.0.0/16`, or `us-west-2a` has no subnet.
- **Infra up user-data failed.** Session Manager, then `/var/log/cloud-init-output.log`. The usual cause is `init` not run yet, so `/openvpn/pki/ca.crt` is missing. On a stock Amazon Linux image, `dnf` can still fail. The base image already has the packages. Build it, then replace the instance.
- **Build AMI is not allowed to read the builder profile or pass its role.** Bootstrap has not been applied since that permission was added. `cd infra/bootstrap` and `tofu apply`, then run Build AMI again. The builder role itself has no policies. Session Manager is not used for the build.
- **A new image did not replace the server.** That is intentional. `ami` is ignored on the running instance. Infra down and Infra up boots the newest image.
- **Plan or Infra up failed on the Elastic IP.** `/openvpn/network/eip-allocation-id` is missing. From the administrator shell, `cd infra/bootstrap` and `tofu apply`. Then run Infra up. The plan cannot succeed before that apply.
- **Client cannot connect.** The server must be up, and the resolver must have the A record for the Elastic IP. The first attach changes the address once. After that, a rebuild keeps the same address. A resolver can keep the previous address for up to the 60 second TTL. A revoked certificate stays revoked.
- **Client got 10.8.0.200 or higher instead of its static address.** OpenVPN dropped privileges and then could not enter `/etc/openvpn/server` (`0750 root:openvpn`), so it never read `ccd/`. The server runs as group `openvpn`, and as user `openvpn` when that account exists. Sync puts the directory and the CCD files back to `0750`/`0640 root:openvpn` on every run, and leaves `server.key` and the tls-crypt key at `0600 root`. The CRL is `0640 root:openvpn` because it is read again on each connection. A running instance still has the old `user`/`group` lines until the next Infra up, which replaces it because user-data changed. Reconnect after that. The `chmod o+x /etc/openvpn/server` hotfix is not needed on the new instance.
- **Tunnel works, `10.20.0.0/16` does not.** The client needs the pushed route (`peer_gonetlogo` true; reconnect if it connected before that push). The GoNetLogo stack's peering has to be up, with `10.20.0.0/16` on the default VPC main route table and `172.31.0.0/16` on the GoNetLogo tables. If the route is there and curl still times out, the task security group does not allow this VPC yet. That follow-up is in Reaching GoNetLogo.
- **Connected, but curl times out.** Windows firewall, or the PC's tunnel is down. `Connection refused` means the packet arrived and Jan is not listening on `0.0.0.0` or the VPN address.
- **Home internet died after connecting.** The profile or the server is pushing `redirect-gateway`. Neither file in this repo does. Disconnect and check the imported profile.
- **Revoke did not drop a live session.** The sync timer restarts OpenVPN within about a minute of the CRL change. `sudo systemctl restart openvpn-server@server` from Session Manager does it immediately.
- **PKI lock is held.** Another add, revoke, or init is running, or a runner was killed. Wait 15 minutes, or delete the SSM parameter `/openvpn/secrets/lock` if you are sure nothing else is writing the CA.
- **Budget mail never arrives.** Open the confirmation link AWS sent to `budget_email`. A GPU left on with both shutdown limits disabled trips the $15 budget in about a day.
- **GPU Infra up says the VPN server is not running.** Run Infra up and wait until the `openvpn` instance is running. GPU Infra up does not start it.
- **GPU Infra up says gpu-server is not active.** Add the client at `10.8.0.14`, then run it again. The workflow does not print the client key.
- **The instance is up and curl times out.** Infra up has not been run since `access.yaml` gained the `gpu-server` rules, or the client tunnel is down. `Connection refused` means the packet arrived and `gpu-api` is not listening yet.
- **GPU Infra up failed on iam:PassRole or iam:CreateRole for openvpn-gpu.** Bootstrap has not been applied since that permission was added. `cd infra/bootstrap` and `tofu apply`, then run GPU Infra up again.
- **GPU Infra up failed with `AuthFailure.ServiceLinkedRoleCreationNotPermitted`.** The `AWSServiceRoleForEC2Spot` role does not exist yet. Create it once from an administrator shell (see After this change is merged), then run GPU Infra up again.
- **Spot launch failed.** Capacity in `us-west-2a` was missing, or the price was above `spot_max_price` ($1.00 unless you changed it). Retry GPU Infra up.
- **The box shut itself down.** The idle timer or the 8 hour limit ran. SSM does not count as activity. SSH to port 22 and calls to port 1337 do. GPU Infra up launches another one.
- **GPU Infra down is not allowed to cancel the spot request.** The same bootstrap apply grants `ec2:CancelSpotInstanceRequests`. Run it from the administrator shell, then run GPU Infra down again.
- **`/health` is ok and `nvidia-smi` shows no process.** The CUDA runtime did not load, so llama-server kept the model in system RAM. Boot now stops before that, and `/var/log/cloud-init-output.log` shows whether `--list-devices` named a CUDA device.
- **GPU Infra up did not see `gpu: API is ready`.** The console lags. From a connected client, `curl -fsS --max-time 10 http://10.8.0.14:1337/health`, or `ssh ubuntu@10.8.0.14` from `linux-box` or `desktop-crnncuc`.
