#!/bin/bash
# OpenClaw EC2 部署脚本
# 用法: ./scripts/deploy.sh <config_file>

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_FILE="${1:-$SCRIPT_DIR/../config/deploy_config.yaml}"

if [ ! -f "$CONFIG_FILE" ]; then
    echo "配置文件不存在: $CONFIG_FILE"
    echo "请复制 config/deploy_config.yaml.example 为 config/deploy_config.yaml 并填写配置"
    exit 1
fi

# 读取配置
source <(grep -E '^[a-z_]+:' "$CONFIG_FILE" | sed 's/:$//;s/: /=/')

# 变量
KEY_NAME="${aws_key_name:-openclaw-ec2-key}"
REGION="${aws_region:-ap-southeast-1}"
INSTANCE_TYPE="${aws_instance_type:-t3.medium}"
WORKSPACE_PATH="${openclaw_workspace_path:-/home/ec2-user/ai-order}"
AGENT_NAME="${openclaw_agent_name:-ai-order}"
GATEWAY_PASSWORD="${auth_gateway_password:-ChangeMe!}"
WEBCHAT_TOKEN="${auth_webchat_token:-}"

# 颜色输出
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log() { echo -e "${GREEN}[INFO]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

echo "============================================"
echo "  OpenClaw EC2 部署脚本"
echo "============================================"
echo "Region: $REGION"
echo "Instance: $INSTANCE_TYPE"
echo "Workspace: $WORKSPACE_PATH"
echo "Agent: $AGENT_NAME"
echo "============================================"

# Step 1: 创建或检查 EC2 实例
log "检查 EC2 实例..."

INSTANCE_ID=$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=openclaw-ai-order" "Name=instance-state-name,Values=running" \
    --output json 2>/dev/null | jq -r '.Reservations[0].Instances[0].InstanceId' 2>/dev/null)

if [ -z "$INSTANCE_ID" ] || [ "$INSTANCE_ID" = "null" ]; then
    log "创建新 EC2 实例..."
    
    # 获取默认 VPC
    VPC_ID=$(aws ec2 describe-vpcs --filters "Name=is-default,Values=true" --output json 2>/dev/null | jq -r '.Vpcs[0].VpcId')
    
    # 获取有公网的 subnet
    SUBNET_ID=$(aws ec2 describe-subnets \
        --filters "Name=vpc-id,Values=$VPC_ID" "Name=default-for-az,Values=false" \
        --output json 2>/dev/null | jq -r '.Subnets[0].SubnetId')
    
    # 创建安全组
    SG_ID=$(aws ec2 create-security-group \
        --group-name openclaw-sg \
        --description "OpenClaw Security Group" \
        --vpc-id "$VPC_ID" \
        --output json 2>/dev/null | jq -r '.GroupId')
    
    # 安全组规则
    aws ec2 authorize-security-group-ingress \
        --group-id "$SG_ID" \
        --protocol tcp \
        --port 22 \
        --cidr 0.0.0.0/0 2>/dev/null || true
    
    # 创建密钥对（如果没有）
    if ! aws ec2 describe-key-pairs --key-names "$KEY_NAME" &>/dev/null; then
        aws ec2 create-key-pair --key-name "$KEY_NAME" --output json 2>/dev/null | \
            jq -r '.KeyMaterial' > ~/.ssh/"$KEY_NAME".pem
        chmod 600 ~/.ssh/"$KEY_NAME".pem
    fi
    
    # 创建 EC2 实例
    INSTANCE_ID=$(aws ec2 run-instances \
        --image-id ami-0cfa3def0945e44ab \
        --instance-type "$INSTANCE_TYPE" \
        --key-name "$KEY_NAME" \
        --security-group-ids "$SG_ID" \
        --subnet-id "$SUBNET_ID" \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=openclaw-ai-order}]" \
        --output json 2>/dev/null | jq -r '.Instances[0].InstanceId')
    
    log "EC2 实例创建中: $INSTANCE_ID"
    sleep 30  # 等待实例启动
else
    log "使用已有实例: $INSTANCE_ID"
fi

# 获取公网 IP
PUBLIC_IP=$(aws ec2 describe-instances \
    --instance-ids "$INSTANCE_ID" \
    --output json 2>/dev/null | jq -r '.Reservations[0].Instances[0].PublicIpAddress')

log "EC2 公网 IP: $PUBLIC_IP"

# 等待 SSH 可用
log "等待 SSH 可用..."
for i in {1..30}; do
    if ssh -o StrictHostKeyChecking=no -i ~/.ssh/"$KEY_NAME".pem ec2-user@$PUBLIC_IP "echo ok" &>/dev/null; then
        log "SSH 连接成功"
        break
    fi
    [ $i -eq 30 ] && error "SSH 连接超时"
    sleep 2
done

# Step 2: 在 EC2 上安装 OpenClaw
log "安装 OpenClaw..."

ssh -o StrictHostKeyChecking=no -i ~/.ssh/"$KEY_NAME".pem ec2-user@$PUBLIC_IP 'bash -s' << 'REMOTE_SCRIPT'
set -e

# 安装 Node.js (NVM)
curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.0/install.sh | bash
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
nvm install 22 && nvm use 22

# 安装 OpenClaw
npm install -g openclaw@2026.5.28

# 创建工作目录
mkdir -p ~/ai-order

# 配置 Gateway
openclaw config set gateway.bind loopback 2>/dev/null || true
openclaw config set gateway.auth.mode password 2>/dev/null || true
openclaw config set gateway.auth.password "AiOrder2026!" 2>/dev/null || true

# 配置 Workspace
mkdir -p ~/.openclaw/agents/'${AGENT_NAME}'
cat > ~/.openclaw/agents/'${AGENT_NAME}'/agent/agent.yaml << EOF
id: '${AGENT_NAME}'
name: AI建单助手
model:
  primary: minimax-portal/MiniMax-M2.7
EOF

# 创建 systemd service
mkdir -p ~/.config/systemd/user
cat > ~/.config/systemd/user/openclaw-gateway.service << EOF
[Unit]
Description=OpenClaw Gateway
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$(which node) $(npm root -g)/openclaw/dist/index.js gateway --port 18789
Restart=always
RestartSec=5
Environment=HOME=$HOME
Environment=PATH=$NVM_DIR/versions/node/v22.22.3/bin:/usr/local/bin:/usr/bin:/bin
Environment=NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt

[Install]
WantedBy=default.target
EOF

systemctl --user daemon-reload
systemctl --user enable openclaw-gateway
systemctl --user start openclaw-gateway

echo "OpenClaw 安装完成"
REMOTE_SCRIPT

# Step 3: 安装 Cloudflare Tunnel
log "安装 Cloudflare Tunnel..."

ssh -o StrictHostKeyChecking=no -i ~/.ssh/"$KEY_NAME".pem ec2-user@$PUBLIC_IP 'bash -s' << 'REMOTE_SCRIPT'
set -e

# 下载 cloudflared
curl -fsSL https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -o /usr/local/bin/cloudflared
chmod +x /usr/local/bin/cloudflared

# 启动临时隧道
cloudflared tunnel --url http://localhost:18789 --no-autoupdate > /tmp/cloudflared.log 2>&1 &
echo "Cloudflare Tunnel PID: $!"

sleep 5
TUNNEL_URL=$(grep -o 'https://[^ ]*\.trycloudflare\.com' /tmp/cloudflared.log | head -1)
echo "Tunnel URL: $TUNNEL_URL"
REMOTE_SCRIPT

# Step 4: 同步 Skill 文件
log "同步 Skill 文件到 EC2..."

rsync -avz \
    --exclude '__pycache__' \
    --exclude '*.pyc' \
    --exclude '.DS_Store' \
    --exclude 'node_modules' \
    --exclude '.git' \
    --exclude 'sessions/' \
    -e "ssh -o StrictHostKeyChecking=no -i ~/.ssh/${KEY_NAME}.pem" \
    "$(dirname "$SCRIPT_DIR")/" \
    "ec2-user@$PUBLIC_IP:$WORKSPACE_PATH/" 2>/dev/null

# Step 5: 配置数据库访问
log "配置 RDS 访问权限..."

# 获取 EC2 安全组
EC2_SG=$(aws ec2 describe-instances \
    --instance-ids "$INSTANCE_ID" \
    --output json 2>/dev/null | jq -r '.Reservations[0].Instances[0].SecurityGroups[0].GroupId')

# 添加 EC2 安全组到 RDS
RDS_SG=$(aws rds describe-db-instances \
    --db-instance-identifier "${db_host%%.*}" \
    --output json 2>/dev/null | jq -r '.DBInstances[0].VpcSecurityGroups[0].VpcSecurityGroupId')

aws rds modify-db-instance \
    --db-instance-identifier "${db_host%%.*}" \
    --vpc-security-group-ids "$RDS_SG" "$EC2_SG" 2>/dev/null || \
    aws ec2 authorize-security-group-ingress \
        --group-id "$RDS_SG" \
        --protocol tcp \
        --port 5432 \
        --cidr "$PUBLIC_IP/32" 2>/dev/null || true

log "数据库访问配置完成"

# Step 6: 生成 WebChat Token
log "生成 WebChat Token..."

if [ -z "$WEBCHAT_TOKEN" ]; then
    WEBCHAT_TOKEN="ocgt_$(openssl rand -hex 24)"
fi

ssh -o StrictHostKeyChecking=no -i ~/.ssh/"$KEY_NAME".pem ec2-user@$PUBLIC_IP "echo 'Token: $WEBCHAT_TOKEN'"

log ""
log "============================================"
log "  部署完成！"
log "============================================"
log "WebChat 地址: https://$(ssh -o StrictHostKeyChecking=no -i ~/.ssh/${KEY_NAME}.pem ec2-user@$PUBLIC_IP 'cat /tmp/cloudflared.log' 2>/dev/null | grep -o 'https://[^ ]*\.trycloudflare.com' | head -1)"
log "Token: $WEBCHAT_TOKEN"
log "密码: $GATEWAY_PASSWORD"
log "============================================"