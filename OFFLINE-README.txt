ticket-gateway 离线端安装说明
=============================

1. 在当前离线服务器上解压：
     tar xzf offline-bundle.tar.gz
     cd ticket-gateway-offline

2. 确认离线网站已经运行，并可通过本机 HTTP 访问。例如：
     curl -I http://127.0.0.1:8080/

3. 安装隧道客户端（8080 替换为网站实际端口）：
     sudo bash offline-install.sh --site-port 8080

   如果网站只监听某个内网 IP：
     sudo bash offline-install.sh --site-port 8080 --local-host 192.168.1.20

4. 验收：
   用手机 4G/5G 打开云服务器安装脚本输出的公网地址
   （有域名：https://域名；无域名：http://云服务器公网IP:9002），
   登录并提交一张带附件的测试工单，在管理后台确认可以收到。

5. 成功后安全删除安装包（其中包含隧道密钥）：
     cd ..
     shred -u offline-bundle.tar.gz

排障：
  systemctl status ticket-frpc --no-pager
  journalctl -u ticket-frpc -n 80 --no-pager

注意：
  * 本脚本需要 root、systemd，适用于 amd64 或 arm64 Linux。
  * 离线服务器必须能出站访问云服务器的 TCP 7000；不需要任何入站端口。
  * 不要将 gateway-client.env 发给无关人员。
