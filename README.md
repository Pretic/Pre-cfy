# Pre-cfy

批量生成使用 Cloudflare IP 的节点链接，支持 **VLESS / VMess（WebSocket + TLS）**，可独立使用，也可与 [Sing-box-Pre](https://github.com/Pretic/Sing-box-Pre) 联动。

## 安装

使用 root 用户执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Pretic/Pre-cfy/main/cfy.sh)
```

## 常用命令

```bash
cfy                         # 读取本机节点
cfy --manual                # 手动粘贴节点链接
cfy --file /root/nodes.txt   # 导入逐行链接或 Base64 订阅
cfy -c                      # 查看本机节点最近一次结果
cfy --update                # 更新脚本
```

在 Sing-box-Pre 中也可以运行 `sb --cfy`，或选择菜单 `11`。

## IP 来源

运行后按提示选择节点和 IP 来源：

1. **Cloudflare 官方网段**：随机生成 IPv4 地址，自行填写数量。
2. **云优选**：读取公开优选列表，回车默认使用这一项；入口默认 IPv4，可选择双栈或 IPv6。
3. **本地 IP 文件**：使用自己准备的 IP 列表。

生成前默认按节点的 Host、SNI 和路径检查 TLS / WebSocket 连通性，临时失败最多重试一次，通过后才写入订阅。检查有总时限，并根据内存限制并发；全失败或某个所选地址族完全无法验证时保留原结果。

这些检查在运行脚本的机器上进行。使用网络不同，实际结果也会不同；导入客户端后仍需测真实延迟，再选择稳定入口。

## 结果

本机节点结果保存在 `/etc/sing-box/cfy-url.txt`，并同步到 sb 综合订阅；手动或文件导入的结果保存在 `/var/lib/pre-cfy/`，完成后会显示具体路径。

更多用法见[使用说明](docs/usage.md)。

## 原作者

基于 [byJoey/cfy](https://github.com/byJoey/cfy) 二次开发，由 Pretic 维护。
