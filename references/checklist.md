# 服务器上线检查清单

下单后逐项核对。能一次跑完的用 `scripts/bootstrap.sh`，剩下的手工验证。

## 一、下单参数

- [ ] 地域：目标地域（如华北1 青岛 `cn-qingdao`）
- [ ] 付费模式：按需 / 抢占式（抢占式会被随机回收）
- [ ] 规格：2 核 2G 足够（`ecs.u1-c1m1.large`）
- [ ] 镜像：Ubuntu 24.04 64 位
- [ ] 网络：默认 VPC
- [ ] 公网：按使用流量，峰值按需（如 50 Mbps）
- [ ] 系统盘：ESSD 40G
- [ ] 登录凭证：密钥对
- [ ] 登录名：`ecs-user`（或 root）
- [ ] 自动释放时间（如需要）
- [ ] 安全组入方向：`22`、`80`、`443`、`<FRP_PORT>`

## 二、SSH 与自检

```bash
IP=<公网IP>; KEY=~/.ssh/id_ed25519
chmod 600 $KEY
ssh -i $KEY ecs-user@$IP 'cat /etc/os-release|head -2; nproc; free -h|head -2; df -h /|tail -1; timedatectl|head -3; sudo -n true && echo SUDO_OK'
```

- [ ] 私钥权限 600
- [ ] 能登录
- [ ] sudo 免密可用
- [ ] 系统 / 资源 / 时区符合预期

## 三、端口连通性

```bash
nc -zv $IP 22 && nc -zv $IP 443 && nc -zv $IP <FRP_PORT>
```

- [ ] 22 通
- [ ] 443 通（不通就是安全组）
- [ ] FRP_PORT 通
- [ ] 服务器自身防火墙未拦（`ufw status` / `iptables -L -n`）

## 四、一键部署

```bash
scp -i $KEY scripts/* ecs-user@$IP:/tmp/
ssh -i $KEY ecs-user@$IP 'sudo bash /tmp/bootstrap.sh <域名> <邮箱> <frp端口> <后端端口> http'
```

脚本会完成：装 nginx → 装 frps → 写配置 → 起服务 → 配反代 → 签证书 → 打印 token 和面板密码。

- [ ] 脚本执行无报错
- [ ] 输出的 token 与面板密码已记录

## 五、域名解析（先于证书，若脚本已代签则事后复核）

```bash
aliyun alidns DescribeDomainRecords --DomainName <主域名> --profile default --PageSize 50
aliyun alidns DescribeRecordLogs --DomainName <主域名> --profile default --PageSize 20
dig +short <域名> A @vip1.alidns.com
for d in 223.5.5.5 119.29.29.29 8.8.8.8; do dig +short <域名> AAAA @$d; done
```

- [ ] A 记录已指向新服务器
- [ ] 无 AAAA 记录
- [ ] 无 DDNS 在改写这条记录
- [ ] 权威 DNS 返回新 IP

## 六、证书

```bash
openssl x509 -in /etc/nginx/ssl/<域名>.fullchain.pem -noout -subject -dates
crontab -l | grep acme
```

- [ ] 证书已签发（非自签）
- [ ] 到期时间已记录
- [ ] 自动续期任务存在

## 七、frp

```bash
systemctl is-active frps nginx
ss -lntp | grep <FRP_PORT>
curl -s -u admin:<面板密码> http://127.0.0.1:7500/api/proxy/tcp
```

- [ ] frps 与 nginx 都是 active
- [ ] frps 监听 FRP_PORT
- [ ] 客户端已连上（clientCounts ≥ 1）
- [ ] 代理已有 `[[proxies]]` 并 online

## 八、端到端

```bash
curl -sI https://<域名>/ | head -1
openssl s_client -connect <域名>:443 -servername <域名> </dev/null 2>/dev/null | grep "Verify return code"
```

- [ ] 公网 HTTPS 200
- [ ] 证书验证 0
- [ ] WebSocket 101
- [ ] 大文件上传不报 413

## 九、交付

- [ ] IP、面板密码、证书到期日已记录
- [ ] 自动释放 / 抢占回收风险已告知
- [ ] 内网 DDNS 已关闭
- [ ] 客户端 `serverAddr` 已指向新 IP
