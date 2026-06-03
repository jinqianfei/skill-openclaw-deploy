# skill-openclaw-deploy

将 OpenClaw AI 建单助手部署到 AWS EC2 的完整方案。支持 WebChat + 飞书 Channel 接入，国内无需翻墙访问。

## 功能

- 一键部署 OpenClaw 到 AWS EC2（新加坡）
- 配置 Cloudflare Tunnel 解决国内访问
- 配置飞书 Webhook Channel
- 设备 Token 免批准登录
- Skill v5.8 自动同步

## 适用场景

- 多人共用同一个 AI 建单助手
- 国内用户访问（不需要翻墙）
- 飞书机器人接入

---

## 部署架构

```
用户浏览器 ──→ Cloudflare Tunnel ──→ EC2 Gateway (localhost:18789)
                (国内直连)              ↓
                                   ai-order agent
                                       ↓
                                   AWS RDS (neo)
```

## 前置要求

| 项目 | 要求 |
|------|------|
| AWS 账号 | 需要创建 EC2、RDS 安全组权限 |
| Cloudflare 账号 | 可选（用于固定域名） |
| Node.js | v22.x |
| openclaw | 2026.5.28+ |

## 快速部署

```bash
# 1. 配置云端信息
cp config/deploy_config.yaml.example config/deploy_config.yaml
# 编辑 deploy_config.yaml，填入你的 AWS 信息

# 2. 运行部署脚本
./scripts/deploy.sh
```

---

## 配置项（deploy_config.yaml）

```yaml
# AWS 配置
aws:
  region: ap-southeast-1
  instance_type: t3.medium
  key_name: your-key-name
  security_group_id: sg-xxxxx  # 可留空，脚本自动创建

# 数据库配置
db:
  host: agenthub-db.xxxx.ap-southeast-1.rds.amazonaws.com
  port: 5432
  database: neo
  user: agenthub
  password: "your-password"

# 认证配置
auth:
  gateway_password: "YourSecurePassword!"
  webchat_token: "ocgt_your_token_here"

# 域名配置
cloudflare:
  tunnel_token: "your-cloudflare-token"  # 可选
```

---

## 踩坑清单

### 1. 设备配对 vs Token 登录
- **问题**：WebChat 每次都需要手动批准（Device Pairing）
- **原因**：用户选择了 Device Pairing 方式连接
- **解法**：登录时选 **Token** 方式，用 `ocgt_xxx` token 直接登录，跳过 pairing
- **预防**：给用户明确的 Token 登录指引

### 2. RDS 访问权限
- **问题**：EC2 无法连接 RDS（`agenthub-db.cjys0msc4x8s.ap-southeast-1.rds.amazonaws.com`）
- **原因**：RDS 安全组没有允许 EC2 所在安全组的 PostgreSQL 访问
- **解法**：
  ```bash
  aws rds modify-db-instance \
    --db-instance-identifier agenthub-db \
    --vpc-security-group-ids sg-your-ec2-security-group
  ```

### 3. Cloudflare Tunnel 临时域名
- **问题**：Cloudflare Tunnel 重启后 URL 变化（`trycloudflare.com`）
- **原因**：`cloudflared tunnel run --token xxx` 每次生成不同 URL
- **解法**：用固定域名或在 Cloudflare Dashboard 创建持久隧道

### 4. Skill 版本同步
- **问题**：EC2 上 Skill 版本落后（v5.3 而非 v5.8）
- **原因**：rsync 同步时 `.git` 目录干扰 + 会话缓存残留旧路径
- **解法**：
  ```bash
  # 排除 .git 和缓存
  rsync -avz --exclude '.git' --exclude '__pycache__' \
    --exclude '*.pyc' workspace/ ec2:/home/ec2-user/ai-order/
  # 清理会话缓存
  rm -f ~/.openclaw/agents/ai-order/sessions/*.jsonl
  rm -f ~/.openclaw/agents/ai-order/sessions/skills-prompts/sha256/*/*.txt
  ```

### 5. Gateway 绑定模式
- **问题**：Gateway 直接监听公网 IP（不安全）
- **原因**：默认 bind=lan 绑定所有网卡
- **解法**：配置 `gateway.bind=loopback`，通过 Cloudflare Tunnel 暴露
  ```bash
  openclaw config set gateway.bind loopback
  ```

### 6. 设备 token 缓存路径问题
- **问题**：会话缓存里有 `/Users/jinqianfei/...` 等本地路径
- **原因**：本地训练产生的 session 文件被同步到 EC2
- **解法**：不同步 session 文件
  ```bash
  rsync --exclude 'sessions/' --exclude '.DS_Store' ...
  ```

### 7. Node 版本管理
- **问题**：systemd 服务使用系统 Node 而非 NVM 管理的 Node
- **原因**：PATH 环境变量没有加载 NVM
- **解法**：在 service 文件设置正确的 PATH
  ```ini
  Environment=PATH=/home/ec2-user/.nvm/versions/node/v22.22.3/bin:/usr/local/bin:/usr/bin:/bin
  ```

### 8. MiniMax API Key 配置
- **问题**：EC2 上 ai-order agent 报 `API key missing`
- **原因**：providers 配置没有同步到 EC2
- **解法**：从本地复制 providers 到 EC2
  ```bash
  scp ~/.openclaw/openclaw.json ec2:/tmp/
  # 在 EC2 上合并 providers
  ```

---

## 文件结构

```
skill_openclaw_deploy/
├── SKILL.md              # 本文件
├── config/
│   └── deploy_config.yaml.example  # 配置模板
├── scripts/
│   ├── deploy.sh         # 主部署脚本
│   ├── setup_ec2.sh      # EC2 初始化
│   └── sync_skill.sh     # Skill 同步脚本
└── docs/
    └── DEPLOY_GUIDE.md   # 详细部署指南
```