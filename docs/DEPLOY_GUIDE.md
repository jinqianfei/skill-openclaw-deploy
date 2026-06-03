# OpenClaw EC2 部署详细指南

## 概述

本部署方案将 OpenClaw AI 建单助手部署到 AWS EC2（新加坡），通过 Cloudflare Tunnel 让国内用户无需翻墙访问，同时支持多人共用。

## 部署架构

```
                            国内用户
                               │
                               ▼
                    Cloudflare Tunnel
                    (https://xxx.trycloudflare.com/chat)
                               │
                               ▼
                    ┌─────────────────┐
                    │   AWS EC2        │
                    │  Singapore      │
                    │  (13.212.x.x)   │
                    │                 │
                    │  OpenClaw GW    │
                    │  localhost:18789│
                    │                 │
                    │  ai-order agent │
                    │                 │
                    │  cloudflared    │
                    └────────┬────────┘
                             │
                             │ VPC 内网
                             ▼
                    ┌─────────────────┐
                    │   AWS RDS        │
                    │  PostgreSQL     │
                    │  neo (agenthub)  │
                    └─────────────────┘
```

## 关键踩坑点

### 1. 设备配对 vs Token 登录 ⚠️

**现象**：每次打开 WebChat 都需要点击 "Approve" 批准

**原因**：OpenClaw WebChat 支持两种连接方式：
- **Device Pairing**：首次连接需要管理员批准，之后该设备永久记住
- **Token**：填入 token 后直接连接，不需要任何批准

**解法**：用户登录时选择 **"Token 登录"**（不是 Device Pairing），填入 `ocgt_xxx` token。

**预防措施**：
- 创建专用的 operator token 发给用户，避免使用 Device Pairing
- 文档中明确标注"请选择 Token 方式登录"

---

### 2. RDS 访问权限

**现象**：`psycopg2.OperationalError: could not connect to server`

**原因**：RDS 安全组没有允许 EC2 访问 PostgreSQL 5432 端口

**解法**：
```bash
# 方法1：将 EC2 安全组添加到 RDS
aws rds modify-db-instance \
  --db-instance-identifier agenthub-db \
  --vpc-security-group-ids sg-rds-default sg-ec2-openclaw

# 方法2：添加 IP 白名单
aws ec2 authorize-security-group-ingress \
  --group-id sg-rds-default \
  --protocol tcp \
  --port 5432 \
  --cidr YOUR_EC2_IP/32
```

---

### 3. Cloudflare Tunnel 临时 URL

**现象**：重启服务后 URL 变化，用户收藏的链接失效

**原因**：`cloudflared tunnel --url` 每次生成不同的临时 URL

**解法**：
```bash
# 使用持久隧道（需要 Cloudflare 账号）
cloudflared tunnel create openclaw-tunnel
cloudflared tunnel route dns openclaw-tunnel yourdomain.com
cloudflared tunnel run --tlsnoverify -service http:18789 openclaw-tunnel

# 或使用固定 Token（Cloudflare Zero Trust 免费计划）
cloudflared tunnel token <your-tunnel-token>
cloudflared tunnel run --tlsnoverify
```

---

### 4. Skill 版本同步

**现象**：EC2 显示 Skill v5.3，而非最新的 v5.8

**原因**：
- rsync 同步时 `.git` 目录干扰，导致同步失败
- Session 缓存残留旧的本地路径引用（`/Users/jinqianfei/...`）

**正确同步命令**：
```bash
rsync -avz \
  --exclude '__pycache__' \
  --exclude '*.pyc' \
  --exclude '.DS_Store' \
  --exclude 'node_modules' \
  --exclude '.git' \
  --exclude 'sessions/' \
  -e "ssh -i ~/.ssh/openclaw-ec2.pem" \
  ./ ec2-user@EC2_IP:~/ai-order/
```

**清理缓存**：
```bash
ssh ec2-user@EC2_IP
rm -f ~/.openclaw/agents/ai-order/sessions/*.jsonl
rm -f ~/.openclaw/agents/ai-order/sessions/skills-prompts/sha256/*/*.txt
systemctl --user restart openclaw-gateway
```

---

### 5. Gateway 绑定模式

**现象**：Gateway 监听公网 IP，暴露安全风险

**原因**：默认 `bind=lan` 绑定所有网卡

**解法**：
```bash
openclaw config set gateway.bind loopback
systemctl --user restart openclaw-gateway
```
然后通过 Cloudflare Tunnel 访问（Cloudflare 已经做了 access control）

---

### 6. Node 版本和 PATH

**现象**：systemd 服务启动失败，日志显示 `node: command not found`

**原因**：systemd 服务的 PATH 不包含 NVM 管理的 Node 路径

**解法**：在 systemd service 文件中设置正确的 PATH：
```ini
[Service]
Environment=PATH=/home/ec2-user/.nvm/versions/node/v22.22.3/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=/home/ec2-user/.nvm/versions/node/v22.22.3/bin/node /usr/lib/node_modules/openclaw/dist/index.js gateway --port 18789
```

---

### 7. 数据库配置

**现象**：`database "neo" does not exist`

**原因**：本地开发用 `neondb`，云端 RDS 用 `neo`

**解法**：在 EC2 的 `.env` 文件或 db_config 中正确配置：
```yaml
db:
  host: agenthub-db.cjys0msc4x8s.ap-southeast-1.rds.amazonaws.com
  port: 5432
  database: neo  # 不是 neondb
  user: agenthub
```

---

## Token 登录配置步骤

1. **生成 token**（在 EC2 上）：
```bash
# 方法：编辑 paired.json 添加 token
python3 << 'EOF'
import json, secrets

paired_file = "/home/ec2-user/.openclaw/devices/paired.json"
with open(paired_file) as f:
    paired = json.load(f)

# 给已批准的设备添加 token
token = f"ocgt_{secrets.token_hex(24)}"
for device_id, device in paired.items():
    device["tokens"] = {
        "operator": {
            "token": token,
            "role": "operator",
            "scopes": ["operator.admin","operator.read","operator.write","operator.approvals","operator.pairing"],
            "issuer": {"kind": "shared-gateway-auth", "generation": "v1"},
            "createdAtMs": 0
        }
    }

with open(paired_file, "w") as f:
    json.dump(paired, f, indent=2)
print(f"Token: {token}")
EOF
```

2. **用户登录**：
   - 打开 WebChat URL
   - 选择 **Token** 登录方式
   - 填入 token
   - 点击连接

---

## 飞书 Channel 配置

飞书机器人通过 Webhook 接入 EC2（EC2 主动连接飞书服务器，国内直连）：

```bash
# 在 EC2 上配置飞书 Channel
openclaw channels add feishu \
  --app-id "cli_xxx" \
  --app-secret "xxx" \
  --bot-name "AI建单助手"
```

飞书 Webhook URL：
```
https://<cloudflare-tunnel-url>/feishu/webhook
```

---

## 常用运维命令

```bash
# 查看 Gateway 状态
systemctl --user status openclaw-gateway

# 重启 Gateway
systemctl --user restart openclaw-gateway

# 查看日志
journalctl --user -u openclaw-gateway -f

# 查看 Cloudflare Tunnel 状态
ps aux | grep cloudflared
cat /tmp/cloudflared.log

# 同步 Skill
rsync -avz --exclude '__pycache__' --exclude '.git' -e "ssh -i ~/.ssh/key.pem" \
  ./ ec2-user@EC2_IP:~/ai-order/

# 清理缓存并重启
ssh ec2-user@EC2_IP 'rm -f ~/.openclaw/agents/ai-order/sessions/*.jsonl && systemctl --user restart openclaw-gateway'
```