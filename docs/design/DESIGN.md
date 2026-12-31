# Home Photo Vault — Engineering Design Specification

**版本**：0.1（设计基线，待 POC 验证）

**日期**：2026-12-31

**目标设备**：Android 手机、常开的 Apple Silicon Mac mini；其他浏览器为渐进增强目标。

**规范语言**：MUST / MUST NOT 为强制约束，SHOULD 为建议，MAY 为可选。

**项目名称**：Home Photo Vault 为暂定工作名，不代表已选定产品名称。

## 0. Executive summary

用用户自己的 Mac mini 作为私人照片的接收、持久化和 Apple Photos 导入节点。Android 优先采用纯 Web/PWA；用户不需要运行 VPN，也不在第三方应用里输入 Apple Account 密码。Cloudflare Pages/CDN 负责分发静态前端，Cloudflare Access/Passkey 负责用户认证，Cloudflare Tunnel 负责向家中的 Mac 转发请求。媒体和敏感元数据在浏览器内加密，Mac 解密、校验、保存原始字节后才签发备份凭证；Apple Photos/iCloud 同步由 macOS 官方机制完成。

核心原则：**Web-first / Native-optional / Encrypted in transit at application layer / Append-only / Content-addressed / Verifiable / Official Apple APIs only**。

真正的备份权威是 Mac 的原始文件库和 ledger，不是 Photos 中的缩略图或浏览器缓存。iCloud Photos 是同步图库而非不可变备份；即使 Apple 同步失败，Mac 原始副本仍可独立恢复。用户接受 Cloudflare 作为静态代码分发和身份提供方的信任风险，但不希望其在正常代理路径看到媒体明文。

### 0.1 已确定与待确认

| 状态 | 决策 |
|---|---|
| 用户确定 | 不要求手机运行 VPN；静态 Web App 部署 CF Pages，利用 CDN；应用层公钥加密，尽可能利用硬件加速；接受 CF 分发 JavaScript 的主动篡改风险。 |
| 讨论形成的设计 | CF Access Passkey、Tunnel、Mac Photos 官方导入；上传与读取分离；不保存或处理 Apple 密码；原始字节及完整性优先；AI agents 大量参与。 |
| 本稿默认（可修改） | TypeScript + Svelte/Vite；Mac 端 Swift/Vapor + SQLite；自定义小型分块上传协议；每块 16 MiB；单用户、多个设备，分别授权；原始 CAS 长期保留。 |
| POC gate | macOS add-only 权限、PhotoKit 导入/后台运行、HPKE/Secure Enclave 互操作、PWA 文件选择原始字节、跨域 Access 登录、Cloudflare 代理使用政策与实际限制。 |
| 暂不决定 | 永久项目名称、实际域名、最低 macOS 版本、外置盘容量、媒体保留期限、是否引入 Native Agent、是否开启全库 reader。 |

## 1. 范围与产品体验

### 1.1 MUST（可部署 MVP）

- PWA：手机浏览器/安装式 PWA 登录，手动多选媒体，上传、暂停、恢复、显示每个文件的真实状态；Mac 离线时不丢失本地待办。支持恢复时用户重新选文件。
- 接收：加密内容分块传输，支持较大的视频、失败重试、重新登录及进程重启后的续传；服务器端支持空间不足、重复文件和崩溃恢复。
- 备份：Mac 保存未经重编码的原始字节，独立计算 SHA-256，持久化 ledger，签发可验证的 `DURABLE` receipt。
- 导入：在官方 PhotoKit 权限约束下创建新 asset；不修改/删除已有图库内容，不移动或删除 CAS 原始文件；失败留记录。
- 读取：MVP 先支持查看自己的备份记录、从 CAS 加密下载原始文件，并提供官方 iCloud Photos 网页的外部链接（浏览器管理 Apple 登录）。
- 所有默认配置 fail closed；无真实凭据和照片进入源码、CI、日志、AI 上下文。

### 1.2 SHOULD（增强阶段）

- 目录选择/递归增量扫描、IndexedDB 队列、可选 OPFS 密文暂存、缩略图与时间线。
- 加密的 Mac PhotoKit 全库只读 gateway，支持 Optimize Mac Storage、原图按需从 iCloud 拉取、分页和多资源媒体；须明确启用。
- 基于 MediaStore 的可选 Android headless uploader：无人值守后台任务、原始照片读取、独立设备凭据。PWA 仍承担 UI。
- 独立备份副本、灾难恢复、iCloud 原图验证、设备撤销及密钥轮换。

### 1.3 非目标

不逆向 iCloud API；不用 Apple SRP、Cookie 提取、Apple 私有 CloudKit Container；不实现双向同步、远端照片编辑/删除、自动清理手机；不默认导入共享图库；不以 Photos 数据库私有 schema 为依赖；不把照片存入 CF Pages/R2/KV/D1；不承诺纯 Web 的永久目录授权、静默定时备份、后台持续上传或 EXIF 完整性；不支持多人共享图库/公共媒体分发；不以自研密码学或 GPU kernel 优化为目标。

### 1.4 界面与交互

| 界面 | 必需内容与行为 |
|---|---|
| 首次配置 | Passkey 登录，API 在线状态，展示 Mac 加密/签名密钥指纹；支持 Mac 本地显示二维码或人工核对；解释 CF 信任边界。 |
| 备份首页 | 已选文件数、未确认数/字节、Mac 已保存数、Photos 已导入数、iCloud 验证数；明确已扫描范围与最后扫描时间，不把未扫描文件算作已备份。 |
| 选择与上传 | 系统 picker；Android Chrome 支持时允许选择目录；选择前告知可能包含 GPS、截图及私人文件；默认仅用户主动选择，不自动扫描整个设备。显示每文件原名、状态、暂停/重试和错误。 |
| 任务详情 | 区分传输、校验、持久化和 Photos 导入；失败可查；源文件缺失时提示重新选取；不提供删除源文件操作。 |
| 图库 | MVP 显示 CAS 已备份对象，支持分页、加密下载；全库 Photos reader 独立 feature flag。缩略图/搜索后续实现，不默认外发。 |
| 设置 | 登录/退出、设备/密钥指纹、存储容量、扫描权限、网络/缓存偏好；本地管理工具负责危险运维操作。 |

所有界面适合手机单手操作、键盘/屏幕阅读器，避免以绿色「全部备份完成」掩盖未知或失败状态。登录过期保留待办；离线显示上次已知状态并标注时间。UI 不使用第三方 analytics、远程字体或运行时 CDN JS。

## 2. 系统架构

```mermaid
flowchart TB
    B[Android / Desktop Browser: PWA + WebCrypto]
    P[Cloudflare Pages / CDN: static only]
    A[Cloudflare Access: Passkey + app JWT]
    T[Cloudflare Tunnel: encrypted API records]
    G[Mac Receiver: auth, limits, decryption, ledger]
    C[(CAS: original bytes)]
    L[(SQLite ledger)]
    I[Local Photos Importer: create only]
    R[Optional Local Photos Reader]
    PH[macOS System Photo Library]
    IC[iCloud Photos: official sync]
    B -->|HTTPS static| P
    B <-->|HTTPS + application encryption| A
    A <--> T
    T <--> G
    G <--> C
    G <--> L
    I -->|read committed original| C
    I <--> L
    I -->|PhotoKit| PH
    R -->|read / fetch resources| PH
    R <-->|restricted IPC| G
    PH <-->|macOS managed| IC
```

### 2.1 部署拓扑

| 域名（占位） | 组件 | 默认策略 |
|---|---|---|
| `photos.example.com` | CF Pages 生产静态站 | 无私人数据；可公开；仅此精确 origin 获准 API CORS。 |
| `api.example.com` | Tunnel → `127.0.0.1:8080` | CF Access 用户白名单；Passkey；本机 JWT 复验；有 `upload` / `read_own_backup` 等 app 权限。 |
| `ingest.example.com` | 可选独立 Tunnel route / listener | Native Agent 专用 Access AUD，单设备身份，仅上传和自己的任务状态；MVP 不创建。 |
| `reader.example.com` | 可选独立 Access AUD / reader API | 仅获全库读取授权的人类用户；MVP 不部署。 |
| `*.pages.dev` / PR previews | CF Pages 测试环境 | 不得访问生产 API；生产 JWT/keys/ledger 不进入 preview。 |

所有域名由用户替换；浏览器和 API 同一注册域但不同 origin。Mac 不开放路由器入站端口，不启用公网 SSH。`cloudflared` 主动出站；网关仅监听 loopback。除必要认证/JWKS 连接和 macOS 自身 iCloud 同步，不允许应用自行向其他服务发起业务网络请求。部署环境不需要 WARP/Tailscale。

### 2.2 Mac 组件与权限

| 组件 | 能力 | MUST NOT |
|---|---|---|
| Receiver/Gateway | 验证身份、接收并解密分块、CAS/ledger 写入、签发 receipt；仅指定目录。 | 不链接 Photos 修改 API、不要求 Photos/TCC 权限、无管理员权限、不执行外部 shell 或用户提供路径。 |
| Importer | 独立签名的本地 app/helper；读取已确认 CAS，调用 PhotoKit 创建 asset，回传结果。 | 无网络监听、无远端命令、无源文件移动/删除、无已有 asset 修改/删除。 |
| Reader（可选） | 独立身份、按 ID 读取资源；通过受限 XPC/Unix socket 返回数据。 | 无远程监听，不暴露任意文件路径/SQL/命令；无修改 API。 |
| Local admin | 初始化/配对、迁移、修复、轮换、审计、备份恢复。 | 不作为公网 API 暴露；危险操作要求明确本地人工确认。 |

优先用不同 OS 身份或签名 sandbox/entitlements 形成可验证的隔离；同一 macOS UID 下的进程划分本身不是安全沙箱。通过本地 IPC 或仅授权的 spool 交付 object ID，不接受任意路径；ledger 写入由 Receiver 统一负责或显式约束其他 writer 的交易范围。PhotoKit app 使用独立 bundle ID/签名和 TCC 授权。实际 add-only 权限不可用时停止自动导入，保留 CAS + 本地人工导入方案；绝不静默升级到 readWrite。Reader 没有 OS 级真正只读授权，需显式接受 readWrite TCC 风险后才能启用，并用极小的只读接口与代码审查约束。禁止给 Receiver Full Disk Access。

## 3. Threat model（信任与隐私）

### 3.1 保护目标

原始媒体（含 EXIF/GPS）、文件名、拍摄时间、内容指纹、图库数据、Apple 凭据、Access Session、服务端私钥、备份状态和原始文件库的可恢复性。

| 威胁 | 防御 / 剩余风险 |
|---|---|
| 正常 CF TLS termination、日志或代理缓存 | 应用层 HPKE + AEAD；敏感字段密文；无媒体 CDN 缓存；大小、时间、IP、域名、请求模式和 Access 身份仍可见。 |
| CF 主动篡改 Pages JS / API 响应 / 用户身份 | 用户明确接受 CF 代码分发信任；本地配对、密钥 pin、签名 receipt 降低误配置和被动替换风险，但不能对抗被篡改的初始/更新 JS。不得宣称对恶意 CF 完全 E2E 安全。 |
| 公网未授权请求、绕过 CF | Access 白名单 + Protect with Access + 本机 JWT 验证、route/role checks、loopback、拒绝默认路由。 |
| XSS、依赖投毒 | 严格 CSP、无运行时第三方代码、输出转义、依赖锁定/审查、preview 隔离、生产发布需人工 approval。XSS 仍可操作已授权文件和密钥。 |
| 丢失手机 / Service Token | Passkey、Session 撤销、设备凭据按设备撤销、上传-only、任务绑定 owner；本地记录/缓存最小化。 |
| 跨用户/设备访问、IDOR、CSRF | 逐请求校验身份/tenant/owner/scope；随机 ID 非授权；Origin/CORS 检查；非简单内容类型/自定义头；不信任客户端提供的身份。 |
| 分块篡改/重排/重放/伪造完成 | AEAD、AAD、不可变 index、epoch/owner 绑定、完整 manifest + full-file hash、签名凭证、幂等提交。 |
| 恶意文件、磁盘耗尽、压缩炸弹、路径穿越 | 限额、严格解析、opaque byte receiver、受控路径、隔离媒体解析、受限工作队列；不解包未知容器。 |
| Mac/磁盘故障、Photos 删除 | 独立原始副本、备份与恢复演练、外置盘/离线副本、明确 durability 范围；本机被完全攻陷或同一盘失效并非加密传输能解决。 |
| AI agents 接触数据或自动引入漏洞 | 合成 fixture、最小授权、独立审查、生产 secrets/真实图库禁止进入 agents；强制测试与发布 gates。 |

Apple Account 只由 macOS 或用户主动访问的官方 iCloud 网页管理。上传 app 永远不获取 iCloud Session、Apple 密码、app-specific password。不要为了应用开启 iCloud web access 或关闭 ADP。CF Access 管理自己的服务登录，不是 Apple OAuth。

## 4. 身份、授权与跨域

1. CF Access 预先创建 self-hosted application，指定用户邮箱/身份白名单，启用 Passkeys；首次注册通过已验证身份，准备第二个 passkey 或恢复途径。Access 的 passkey 登录不是授权本身；先认证，再按 policy 授权。
2. 浏览器跨 origin 使用 `fetch(..., {credentials:'include', cache:'no-store'})`；登录/续期通过顶层导航到 API 登录完成页，再重定向到固定 allowlist 的 Pages URL；不在跨域 fetch 中跟随登录 HTML，也不用 iframe 或传递 token 到 URL。实际 PWA Cookie 与 SSO 行为 POC 验证。
3. 生产 API 配置精确 `Access-Control-Allow-Origin: https://photos.example.com`、`Access-Control-Allow-Credentials: true`、`Vary: Origin` 和有限 methods/headers。Access 可在 Edge 回答 preflight（首选）；若改为 bypass OPTIONS 到 origin，必须验证 Protect with Access 组合行为，且 OPTIONS handler 无业务数据/副作用。所有非 OPTIONS 路由认证。拒绝 null/preview/wildcard Origin 和非预期 content-type；浏览器变更请求要求固定自定义头，origin 不匹配拒绝。原生请求另行身份策略，不依赖 CORS。
4. `cloudflared` Protect with Access 必须设置 team/audience；origin 再用成熟 JWT 库验证 `Cf-Access-Jwt-Assertion` 签名（默认 RS256）、固定 issuer、aud、exp、nbf（若有）、token type、identity claims；JWKS 固定 team host，限制刷新/TTL，未知 kid/过期/算法不符 fail closed。不可凭 header 存在或邮箱字符串信任。仅用已验证稳定 subject 或服务 token 标识映射到本地 principal，邮箱只作为受控 enrollment 策略的一部分；不混用人类和机器身份。CF 受信任的边界包括其签发 JWT。
5. 应用级权限：`backup.upload`, `backup.status.own`, `backup.read.own`, `photos.read`（后续）、`local.admin`（仅本机）。单用户多个设备但 schema 保留 owner。每个 upload/receipt/resource 请求都检查 owner 和权限。读取 PhotoKit 全库属于额外敏感授权，默认关闭。Native Agent 单设备 service token 或 Managed OAuth + app scope，独立 AUD；仅上传与其自己的状态，无图库读取；密钥存 Android Keystore 支持的存储中，撤销设备及 active sessions。PWA 不持有 service token，不把 JWT 放 localStorage、日志或 query string。
6. 退出时清理解密缓存、文件 handles/队列中可识别的本地资料（未确认待办由用户选择保留或清除；不伪装为已备份）；撤销 Passkey 不等于撤销 Session。Mac 管理端可立即禁用 principal / device。Web App 不实现自有账号密码库或自建 OAuth server。

## 5. 密码学与协议安全

### 5.1 标准与密钥

| 用途 | v1 决策 |
|---|---|
| 封装数据密钥 | RFC 9180 HPKE base mode，DHKEM(P-256, HKDF-SHA256) 0x0010，HKDF-SHA256 0x0001，AES-256-GCM 0x0002。 |
| 大数据 | AES-256-GCM，96-bit nonce，128-bit tag；分块独立认证。 |
| 内容指纹 | SHA-256 原始字节（服务端独立重新计算）。 |
| 签名 | 独立 P-256 ECDSA / SHA-256，公钥与加密密钥分离；固定签名编码 IEEE P1363 64 bytes。 |
| 编码 | UTF-8；JSON 控制消息采用 RFC 8785 JCS canonical encoding，拒绝重复键、非规范字段或超出安全整数范围；binary chunk body 为 ciphertext || 16-byte tag。公钥使用 P-256 SEC1 uncompressed 65 bytes，base64url 无 padding。 |
| 随机 | Browser `crypto.getRandomValues` / OS CSPRNG。 |

采用经过审查的 HPKE 库（浏览器端需支持 WebCrypto-backed P-256；候选 `@hpke/core`，由 POC 核对当前包/API/license/maintenance）和 CryptoKit/成熟实现。WebCrypto `subtle.encrypt`/`decrypt` 负责 AES；CPU AES/PMULL 等加速由浏览器/OS 决定，不承诺硬件支持或吞吐量。Apple Secure Enclave P-256 KeyAgreement 和 Signing 为首选；必须实测 HPKE Recipient 是否能使用硬件 key 类型及无人值守授权。若不可行，仅经用户批准使用 Keychain 保护软件 P-256 key，且记录 ADR；不得自写 KEM 或静默降级。Secure Enclave 不用于批量 AES 操作。长期私钥不进入日志、配置、浏览器、CI。服务端长期 key ID 为 SHA-256(标准公钥 bytes) 的 base64url，另有 `purpose`、版本、有效期；加密和签名公钥必须各自配对。

参考 HPKE 标准测试向量、WebCrypto 与 CryptoKit 交叉测试。禁止用非对称算法直接处理整个文件，禁止 AES-CBC/ECB、无 tag、常量全局 DEK、Math.random、手写 AES/ECC/HKDF/HPKE。注意 WebCrypto `digest` 不是 streaming；大文件使用经过审查的 incremental SHA-256（实现及内存实测），禁止 `file.arrayBuffer()` 读入整个多 GB 视频。

### 5.2 信任建立、轮换、恢复

- Mac 本地 CLI 显示 instance UUID、加密/签名公钥及 SHA-256 指纹；生成可扫描/手输的配对信息。PWA 首次登录获取 `/v1/keys`，展示并核对；不匹配时停止上传和读取。保存 pin 与 instance ID 在 IndexedDB；无 pin 或 site data 清空时重新配对。CF 可信代码分发的假设仍成立。
- 轮换：新 key descriptor 由旧签名 key 签名；客户端验证后更新。未完成上传用已登记 epoch key 处理；旧解封装 key 在所需任务处理完或明确放弃后退役。撤销/疑似泄露要求本地人工重配对，不接受 API 自动替换 pin。签名历史公钥随 receipt verifier 保留。
- 不可导出 Secure Enclave 私钥不视为可迁移备份。MVP 允许未解密/未完成的任务重新上传；已持久化的 CAS 与 ledger 独立于上传解密 key。可选 offline recovery recipient 需明确威胁模型、独立 key escrow、双 recipient envelope 和恢复测试后才启用，不自动导出私钥。
- 本地磁盘启用 FileVault，外置备份卷启用独立加密和密钥恢复。无人值守解锁与安全性取舍明确记录。Mac 接收后保存原始明文（受磁盘加密和权限保护）；因此此方案是 client→Mac 传输保密，不声称 Mac/Apple 无法读取照片。

### 5.3 Upload protocol v1：immutable upload + encryption epoch

这是应用层 framing，不是新密码学原语。必须有独立协议审查和 TS/Swift fixtures；不得将下述设计未经审查称为生产安全认证。选择 epoch 是为了在浏览器刷新/进程丢失后真正恢复进度，同时避免持久化或复用未知 nonce 状态。所有默认大小是工程初值，可调但有严格上限。

**文件身份与计划**：客户端以选定文件的实际字节计算 `sha256`、`totalBytes`；预读 hash 可以单独一趟 I/O，不能仅信任 name/mtime。用户提供的文件对象、文件名、MIME、日期均不可信。客户端每次重新选择/恢复时重新校验 hash 和长度；变化则新建 upload，不覆盖已有对象。预读时仍可能文件变化，最终 Mac 的独立 hash 是权威。上传初始化是一个加密控制请求（见 5.5），包含随机 `clientRequestId`、媒体元数据、预期 hash、长度和计划；服务端绑定 principal、随机 `uploadId` 和 chunkSize（默认 16 MiB，上限 32 MiB，最小 1 MiB，可在初始化选定且之后固定）。分块数 `ceil(totalBytes/chunkSize)`；零字节/超限拒绝，chunk count <= 2^20，文件最大默认 64 GiB（配额可降低），每请求严格长度限制。明文 hash/name 不放 header/URL/日志。协议不需要 tus 扩展，选择更小的 index-based 幂等 API；如改用 tus，必须证明 AEAD framing 与 offset 对齐、重试和认证语义等价。

**每个加密 epoch**（每次创建或客户端重启/状态不确定时创建新的 epoch，不必重新上传已确认分块）：

1. 浏览器生成新随机 32-byte DEK、新随机 128-bit `epochId`。每个 epoch 只属于一个 `uploadId`、一个用途、一个客户端加密执行上下文。DEK 在封装前仅短暂存在于内存，导入 WebCrypto non-extractable AES key 后尽力清理 raw bytes；不承诺 JS 物理清零。不持久化 DEK，刷新/崩溃/多 tab 接管一律使用新 epoch 和新 DEK。
2. 用 Mac pinned encryption key 执行一次 HPKE `Seal`，封装 DEK。`info = UTF8('home-photo-vault/v1/upload-epoch')`；`aad = JCS({v:1,kind:'epoch',instanceId,uploadId,epochId,recipientKid})`。登记 `enc`、`wrappedDek`、`recipientKid`（base64url），服务器认证 owner 后检查 idempotency、key id 和 nonce/长度，解封并将 epoch DEK 存入受本机持久 key 保护的 ledger（使用成熟 AEAD/key wrapping，持久 KEK/唯一 nonce、独立 ADR），或仅保存原始 HPKE envelope，按需重新解封并短期 RAM cache；**默认后一种**，不持久化明文 DEK。限制 epoch 数/速率，例如 128/任务（可配置，超限可人工重建任务）。
3. 对每个尚未确认的 chunk，分配此 epoch 的唯一 index；nonce 为 4 bytes 全零 + 8 bytes big-endian chunk index（0-based）。同一 epoch 对同一 index 只能调用一次 Seal；单 worker 内原子 reserve before encrypt，禁止多 tab 共享 epoch。网络重试直接重发同一 ciphertext；若 ciphertext 不在内存或 OPFS，且需要重试，创建新 epoch + DEK，不能再次 Seal 同一个 (key,nonce)，即便认为明文相同也不例外。刷新后查询服务器已持久化 bitmap/missing ranges，重新选择并 hash 原文件后只加密缺失块。可选 OPFS 仅保存已密封的 ciphertext，不作为唯一备份。避免同步 JS 调用间跨 worker 共享未保护状态。
4. `aad = JCS({v:1,kind:'upload-chunk',instanceId,uploadId,epochId,index,totalBytes,chunkSize,chunkCount,plainBytes})`，所有字段固定类型（整数、ASCII identifiers）。通过 `PUT .../chunks/{index}` 上传 `ciphertext || tag`，header 包含 epochId；服务端基于数据库而非客户端声明重新构造 AAD，拒绝错误长度/index/epoch/owner/协议版本。最后一块精确为剩余字节。不能在认证 tag 验证前写入可提交的明文区；可 bounded memory 解密后再写。
5. 成功接受的 chunk index 不可被覆盖。服务端持久化 plaintext chunk 和独立 hash，按 `(uploadId,index)` 唯一约束，ACK 只能在数据与 ledger 安全落盘后发出；重复请求若认证后解密的 plaintext hash 和长度一致，返回原 ACK；冲突返回 409，不修改已存 chunk；对重复请求仍验证认证与 tag。并发请求同一 index 串行化或 compare-and-set。旧 epoch 的合法 ciphertext 可重放但没有额外副作用，撤销身份仍拒绝。
6. 全部块 ACK 后提交：服务端按 index 顺序读取所有块并计算全文件 SHA-256/长度，与初始化时认证加密的 expected manifest 比对；不能仅比较 per-chunk hash 或客户端声明。丢块、串块、尾部截断、hash 不符保持未确认，不能导入。全文件正确后 CAS 原子发布，提交 ledger 和签名 receipt；`POST commit` 幂等，响应丢失可重新请求同一 receipt。只有服务端确认结果才能进 `DURABLE`。

加密 epoch 的 nonce 唯一性依赖 CSPRNG、新 DEK、不复用 epoch、单 owner worker、counter/index 范围以及重试纪律，而不是浏览器数据库持久化可靠性。若未来改 framing，必须新版本并重新审查。开发环境允许可重复 fixtures，但测试固定密钥/nonce 严禁进入生产随机路径。

### 5.4 Backup receipt

Mac 生成签名 payload：`{v:1,kind:'backup-receipt',instanceId,ownerId,uploadId,objectId,sha256,sizeBytes,state:'DURABLE',committedAt,receiptId,signingKid}`，时间 RFC3339 UTC；签名输入 `UTF8('home-photo-vault/v1/receipt\n') || JCS(payload)`；ECDSA SHA-256 raw P1363 64 bytes。payload 和 signature 放入加密控制响应；禁止明文 hash/文件名经 API 返回。receipt 只有 object durable、ledger commit 后才签发并保存；若签名失败，UI 显示 durable 待凭证确认，重启可重签或读取已存 receipt；不撤销原始文件。客户端验证 pin、instance、owner、upload ID、hash/size、state、签名，再显示「已验证保存在 Mac」。本地保存 receipt 可供独立 verifier 验证；签名是 Mac 的声明，不是对将来存活或 iCloud 同步的证明。

### 5.5 加密控制面与读取

除登录、随机 ID、公开 key descriptor、无敏感内容的健康/错误码、chunk index/长度等必要路由字段外，控制请求和响应均加密。包括 manifest、文件名、hash、拍摄时间、查询、状态详情、receipt、缩略图和原图。不要在 URL、HTTP headers、CF Access 日志中放用户媒体数据。统一 `application/octet-stream`（chunks）与 `application/json`（仅外层 envelope）；所有错误只含稳定 code/随机 request ID，详细用户信息在加密 payload。

**控制请求**：每个请求生成新的 client P-256 ephemeral recipient key pair（WebCrypto，私钥不导出），构造 `requestId` 随机 UUID。用 pinned Mac key 进行一次 HPKE base-mode Seal，`info='home-photo-vault/v1/control-request'`，AAD 为 JCS `{v,kind,instanceId,requestId,method,route,recipientKid}`（route 是规范化的已定义路由，含需要绑定的随机 ID；不能包含秘密）。密文内携带 client response pubkey、业务参数；服务器验证 Access、owner、route、解密、大小/幂等。单次 HPKE context 只 Seal/Open 一次。

**控制响应**：Mac 使用请求中经 AEAD 保护的 client pubkey 新建 HPKE context，`info='home-photo-vault/v1/control-response'`，AAD 绑定 `{v,kind,instanceId,requestId,method,route,httpStatus}`；密文内含 response payload。HPKE base mode 本身不证明 sender 身份；需要服务器真实性的 manifest/receipt/读取内容由 Mac 独立签名，按规范验证。客户端仅接受与当前未完成 request 匹配的响应；任何 CF 主动篡改 JS/认证的剩余风险见 threat model。无需发明自建 WebAuthn 或 JWT 体系。对不需要敏感内容的 chunk ACK 可返回无敏感字段的固定状态；客户端最终以签名 receipt 为准。

**MVP 下载**：客户端通过加密控制请求提交 objectId，Mac 授权并返回带签名的 manifest（包含 requestId、objectId、size、sha256、chunkSize、chunkCount、downloadId、expiry、client recipient pubkey hash、signingKid）和 HPKE 封装的新随机 download DEK。签名域 `home-photo-vault/v1/download-manifest\n` + JCS。Mac 为每个 download session 的每个 chunk 只 Seal 一次（nonce 同 5.3 的 index 格式，但独立下载 key，AAD kind 为 `download-chunk`，绑定 downloadId、objectId、index、lengths、instance）。服务器可使用有界临时密文 cache 以原样重放；若丢失、过期、进程重启或无法确定状态，销毁该 session 并创建新 downloadId/key；客户端已验证分块可按 index 保存、继续获取缺失数据，最终比较完整 hash。每个请求重新做 Access 与 owner 授权；key 只发给当前请求中的客户端 key。MVP 先支持逐块落到用户选择的可写文件 handle（临时/完成提交）或 OPFS；不支持该 API 时在明确内存/存储限额内 Blob 下载，超限显示不支持，绝不把多 GB 视频整体载入 RAM。下载临时失败不可伪装成完整文件。浏览器生成 object URL 后及时 revoke，不能在公共 CDN 缓存。

**后续 reader**：PhotoKit reader 返回多资源（原图/视频、RAW、Live Photo components 等）而不是任意 filesystem path；Mac 先取得受限临时文件/资源快照、hash，再用同样下载协议。列表、搜索、thumbnail 用加密控制面或记录式 AEAD；不直接将 tunnel URL 放进 `<img>` / `<video>` 让明文从 CF 过。缩略图解码、ObjectURL 或 MediaSource/流式播放需独立 POC；V1 允许整文件下载/小文件预览而非承诺原生级 4K streaming。官方 iCloud.com 是独立 fallback，由用户浏览器访问，不复用其 session。

## 6. HTTP API contract（候选 v1）

所有 routes 除 `GET keys`/bootstrap/health 外默认 Access 认证；实际上 MVP 将这些也置于 Access 后，health 仅本地或只显示无敏感 online 状态。请求 body schema 与 response fixtures 应在 `packages/protocol` 维护，OpenAPI 3.1 + JSON Schema 描述外层/解密后结构。任何 schema 未定义字段、路径不规范、超过尺寸限制均拒绝；禁止 `DELETE` 以及任意文件路径输入。

| Method / route | 权限 / 语义 |
|---|---|
| `GET /v1/keys` | authenticated; instance/key descriptors only，pin bootstrap。 |
| `GET /v1/auth/session` | authenticated; 最小身份/online，供顶层登录跳转固定 Pages URL；不回传 JWT。 |
| `POST /v1/uploads` | upload; encrypted manifest, clientRequestId；重复返回同一 uploadId，内容不同 409；不跨 owner 泄漏 dedup。 |
| `POST /v1/uploads/{id}/epochs` | upload; HPKE epoch envelope；idempotent registration。 |
| `PUT /v1/uploads/{id}/chunks/{index}` | upload; AEAD ciphertext + tag；同一 index 不覆盖；ACK only durable。 |
| `POST /v1/uploads/{id}/status` | own status; encrypted response: missing ranges, state/error, receipt availability；不信任本地缓存。 |
| `POST /v1/uploads/{id}/commit` | upload; encrypted request，验证全文件；幂等返回 receipt 或 processing state。 |
| `POST /v1/backups/list` | read-own; 加密分页游标、metadata；不返回其他 owner 数据。 |
| `POST /v1/downloads` | read-own; encrypted create request；signed manifest + wrapped download DEK。 |
| `GET /v1/downloads/{id}/chunks/{index}` | read-own; immutable ciphertext record；授权与 session expiry；无敏感 query。 |
| `POST /v1/photos/query` | optional photos.read; 默认 disabled/404。 |
| `POST /v1/photos/resources` | optional photos.read; resource snapshot/manifest，后续。 |

`POST status` 不是修改语义，只为让敏感查询使用 encrypted body。`POST commit` 可异步返回 202，客户端轮询；重试不得导致重复发布/签名不同状态的凭证。`401/403` → auth required/forbidden；`409` → conflict；`413` → request too large；`422` → invalid crypto/manifest/format；`429/503` → retry with jitter/Retry-After；`507` → no space，暂停接收。外层错误不含文件/用户信息。重试需区分 authentication、validation、transient、storage blocked。不要把未知 2xx HTML 当作 ACK，严格验证 content-type 和 schema。Header 仅 transport version / request ID / epoch ID 等非敏感数据。

## 7. 备份状态机与持久化

### 7.1 分离三类状态

| 维度 | 状态 |
|---|---|
| Android/PWA 发现与读取 | `DISCOVERED`, `NEEDS_PERMISSION`, `HASHING`, `READY`, `NEEDS_RESELECT`, `SOURCE_CHANGED` |
| Mac backup transaction | `CREATED`, `RECEIVING`, `COMMITTING`, `DURABLE`, `BLOCKED`, `FAILED_RETRYABLE`, `FAILED_PERMANENT`（保留记录；允许人工修复后重试） |
| Photos delivery | `NOT_REQUESTED`, `QUEUED`, `IMPORTING`, `IMPORTED`, `IMPORT_UNCERTAIN`, `IMPORT_BLOCKED`, `UNSUPPORTED`, `CLOUD_UNKNOWN`, `CLOUD_VERIFIED`（独立证据） |

实现中 Photos import status 与 cloud verification status 用两个字段，避免云验证覆盖导入历史；表内上行为概念枚举。`DURABLE` 是原始字节已持久化+独立 hash 匹配+ledger 提交，不因后续 Photos 失败回退。若发现损坏/丢盘，另设 `integrity_health=CORRUPT/MISSING/UNKNOWN` 并告警，不再显示为可安全恢复。只有经客户端签名验真的 receipt 才可展示「Mac verified」。

```mermaid
stateDiagram-v2
    [*] --> CREATED
    CREATED --> RECEIVING
    RECEIVING --> COMMITTING: all chunks durable
    RECEIVING --> BLOCKED: quota / source / auth
    BLOCKED --> RECEIVING: resolved
    COMMITTING --> RECEIVING: missing or incomplete
    COMMITTING --> FAILED_PERMANENT: digest mismatch
    COMMITTING --> DURABLE: CAS and DB commit
    DURABLE --> DURABLE: retry returns same record
```

Photos 独立流程：`QUEUED -> IMPORTING -> IMPORTED`；若进程在 PhotoKit side effect 附近退出则 `IMPORT_UNCERTAIN`，不是自动再次导入。`IMPORT_BLOCKED / UNSUPPORTED` 不影响 Mac 副本。iCloud cloud state 默认 `UNKNOWN`，单独验证后才 `VERIFIED`。

### 7.2 Ledger schema（逻辑模型）

SQLite 开启 foreign keys、WAL、适当 busy_timeout、`synchronous=FULL`；macOS 评估 `fullfsync`/文件 `F_FULLFSYNC` 对耐久性与性能的影响。显式 schema migrations、版本备份、测试回滚/恢复。使用事务和约束，不能用 SharedPreferences/IndexedDB 作为 Mac 权威。所有 key/nonce 状态、receipt 的实现必须通过安全审查。

| Table | 关键字段及约束 |
|---|---|
| `principals` / `devices` | id, verified_subject, role/scopes, revoked_at; service identity distinct；本地初始化。 |
| `uploads` | id, owner_id, device_id(optional), client_request_id, expected_sha256, size_bytes, chunk_size/count, state, created_at, updated_at, error_code, object_id nullable；unique(owner,client_request_id)。 |
| `upload_epochs` | upload_id, epoch_id, recipient_kid, enc, wrapped_dek, created_at; PK(upload_id,epoch_id)，不得更新 envelope。 |
| `chunks` | upload_id,index,plain_size,sha256,storage_id,committed_at；PK(upload_id,index)，durable only。 |
| `objects` | object_id (random public ID), owner_id, sha256, size, internal_storage_key, durable_at, integrity_health, last_verified_at；unique(owner_id,sha256,size)。 |
| `backup_entries` | entry_id, owner_id, upload_id, object_id, encrypted-at-rest metadata if configured / protected by disk, provenance, original_name, media_type, timestamps; preserve different observations with same bytes。 |
| `receipts` | receipt_id, upload_id UNIQUE, canonical_payload, signature, signing_kid。 |
| `imports` | import_id, object_id, resource_manifest, state, attempt_id, asset_local_id nullable, attempts, next_retry_at, error_code；policy default one import per object, multiple distinct source entries retained。 |
| `cloud_checks` | object_id/import_id, evidence_type, verifier, verified_at, size/hash comparison, result；不存 Apple token。 |
| `audit_events` | sequence, timestamp, component, action, opaque IDs, result/error_code；无真实文件名、hash、secret 或 EXIF。 |

CAS 可以使用 owner-scoped `<protected-root>/objects/<owner-internal>/<sha-prefix>/<sha>`，路径仅由服务端验证生成，永不接受客户端路径。对外使用随机 objectId，不暴露内容 hash；数据库中 hash 属敏感数据，Mac 文件系统/卷加密和 ACL 保护。同 hash/size 发现已有 object 时仍检查其实际健康/完整性；必要时按原始字节比较或复算，不依赖单一旧 ledger。默认每 owner dedup，不跨 owner 泄漏存在性；相同字节但不同名称/路径记录为独立 provenance。冲突、缺失或 hash 不一致 quarantine 并告警，不能覆盖健康对象。

### 7.3 磁盘提交和崩溃恢复

1. 受控 staging（同 volume）使用随机文件名、权限 0600/目录 0700；防 symlink/hardlink/path traversal；流式接收、严格长度、并发/空间限额。chunk 先 AEAD 验证，然后写 temp、sync、原子 publish（禁止覆盖），同步相关目录，再记录 chunk 事务并 ACK。
2. Commit 取得 upload lock，重新读取 ledger，按顺序流式合并并 hash，写同 volume staging 原图，完整验证后 sync，使用无覆盖原子发布（平台支持的 no-replace/link 方案需测试），sync 目标目录；再执行 SQLite object + backup entry + import queue + durable 状态事务。数据库与文件系统没有共同原子事务，明确 recovery 扫描 orphan/partial/committed-missing。Receipt 不能先于此顺序。持久化承诺限于所选 OS/FS/设备保证，不宣称抗所有断电/硬件故障。
3. 若 crash 发生在 CAS 发布后 ledger 提交前，恢复根据 upload journal/manifest 验证 orphan 并完成 transaction，或隔离待人工处理；不得把未验证对象直接发布。若 ledger 指向不存在/损坏文件，标记 integrity failure 并停止发新成功凭证。清理仅限可证明的未提交 staging/已提交任务的冗余 chunk，且不删 authoritative object。已确认的 CAS/ledger 不自动淘汰；取消仅停止工作、标记记录，未完成 staging 的本地 GC 保留 tombstone/audit。GC 不暴露公网删除接口。
4. 失败持久化，重试指数退避 + jitter，区分不支持/权限/超限/文件改变/磁盘满；无「重试五次就忘记」。计划的限额（初值：2 个并发文件、每文件 2 个在途 chunk，1 个串行 importer；按设备/owner/全局上限）及 disk free reserve（默认 max(10 GiB, volume 10%) 可配置）强制执行；留意 staging chunks + assembly + Photos import 的多倍峰值占用，Photos 可能优化但不能假定立即释放空间。拒绝空间不足并可恢复。若 CAS 外置卷未挂载/身份不符，不得偷偷写到内置盘同路径。
5. 定期本地 scrub（按配置，例如每周抽样/周期性全量 hash）和 SQLite integrity check；维护只读历史，不自动替换损坏文件。备份 ledger 使用 SQLite backup API 或一致性快照，不直接复制运行中的 db 忽略 WAL。CAS+ledger+receipt public keys+config 的第二独立副本，定期演练恢复；初始单盘不提供灾难级保障。

## 8. PhotoKit / iCloud

- 目标是 Mac 用户的 System Photo Library（使用真实 iCloud Photos enabled 状态人工确认），而非直接编辑 `.photoslibrary` 数据库。Importer 独立签名，初次 GUI 运行请求 `.addOnly`，配置 SDK 要求的 Info.plist usage descriptions、sandbox entitlement，验证 TCC 隔离和后台 LaunchAgent 场景。没有 verified add-only permission 时 fail closed；先做手动导入或单独批准更高权限 ADR，不在默认 MVP 自动升权。
- `PHPhotoLibrary.performChanges` / `PHAssetCreationRequest` + `addResource(with:fileURL:options:)`，使用文件 URL、正确 resource type、文件名/日期（若可从原始资源可靠解析）；`shouldMoveFile=false` 或等效复制语义，CAS 永不被 Photos 移动或删除。不要先解码重编码。PhotoKit 需要真实文件扩展名时用独立安全的临时 copy，非任意用户路径。JPEG/HEIC/PNG/MP4/MOV 等逐格式 POC；RAW、Android Motion Photo、Live Photo paired resources、HDR、metadata sidecar、编辑版本等保留原始字节，未确认 Photos 支持则标为 UNSUPPORTED，不静默转码或拆解后声称等价备份。多资源 asset 的 manifest 与导入规则是后续明确的版本扩展。
- 写入 import intent/attemptId 再调用 PhotoKit。尽可能保存 placeholder/localIdentifier 和回调结果，但这与 SQLite 不存在跨系统事务。若 crash 发生在 PhotoKit 已创建而 ledger 未确认时，标 `IMPORT_UNCERTAIN`。MVP 禁止盲目自动重复导入；可本地人工核对，或 reader opt-in 后按候选 asset 原图 hash 匹配进行受控 reconciliation；宁可待确认，也不删除已有 asset。不能保证 exactly-once。CAS content dedup 与 Photos asset dedup 是不同语义。
- `.addOnly` 不允许任意列图库；不要借用 Photos readWrite 权限来「顺便」确认云端。`performChanges` 成功只说明本地 Photos import；`PHCloudIdentifier`、能在本机下载、Mac Photos 全局同步图标均不证明某个 asset 云端已持久化。默认 `CLOUD_UNKNOWN`；独立验证可从另一台 Apple 设备下载 unmodified original、与对应 CAS hash/size 比较，记录时间/方式，仍不是永久保留保证。如果 Photos 返回经转换的字节，记录 byte mismatch/format-specific behavior，不自动把它当成功或原件损坏。
- Reader 可选：`PHAssetResourceManager` + `PHAssetResourceRequestOptions.isNetworkAccessAllowed = true`，支持 Optimize Mac Storage 的按需下载（取决于权限/网络/Photos 状态）。列表分页、资源映射、本地受控缓存/配额；不执行修改 API。Mac 离线时 PWA 可继续显示已缓存的非敏感状态，云图库官方网页可独立访问，PWA reader 不可用。
- LaunchAgent 需要真实测试：屏幕锁定、登录/退出、重启、FileVault preboot、睡眠、照片权限撤销、iCloud 离线/配额满。不能宣称常开 Mac 一定能无人值守导入；Receiver 可独立持续接收（具体 launchd/磁盘解锁约束需验证）。

## 9. Web/PWA 实现细节

- Svelte + TypeScript + Vite（默认；可替换为 React，经 ADR），静态输出，无 Pages Functions/后端 secret。PWA manifest、Service Worker 缓存 app shell/hashed static assets only；API/media 不进入 Cache API，`cache:'no-store'`。HTTPS secure context。更新提示避免正在上传时强制 reload；版本兼容协商，旧协议不可用则保留待办并安全阻塞。部署后可 rollback 静态版本，服务端保持明确兼容窗口。
- IndexedDB：source handles（支持时）、随机 task/upload IDs、状态、last scan scope、key pins、receipt（本机敏感数据，默认最少存储，用户可清除）、协议版本；浏览器存储并非可靠备份，site data 被清理后可以根据 Mac ledger/重新选择文件恢复。OPFS 仅可选缓存密文/临时下载，配额检查；`navigator.storage.persist()` best effort。不要把明文完整图库和 DEK 持久化到浏览器 storage。
- 文件获取：`<input type=file multiple>` 为最小兼容路径；`showDirectoryPicker` 或 `webkitdirectory` 做 feature detection、用户主动 gesture、read-only 目录访问、递归扫描。不能保证持久权限、跨浏览器行为或所有 Android 目录可访问；重新授权提示，保留扫描 checkpoint，仅在任务持久化时推进。清空站点数据/MediaStore 重建需要完整 reconciliation，不能认为未发现的文件已经备份。
- `File.slice()` + Web Worker + bounded queue；预 hash incremental、每块 AES-GCM、网络 fetch、AbortController。默认并发 2，回压，避免多份 ArrayBuffer 拷贝；AES-GCM 由 WebCrypto 调用，不用 WebGPU/自写 WASM crypto。按真实 Android 设备测 1/4/8/16/32 MiB 的吞吐、峰值 RAM、耗电与失败率，再调整；每文件 chunkSize 初始化后不可改。Cloudflare 单请求上限/timeout 下选择 16 MiB，低速网络在下个任务选小块，不在同一任务中改变 offset layout。
- 长传输、Background Sync、Periodic Background Sync、Web Share Target 均为 feature detection / best effort；用户主动前台打开或恢复是 MVP 的可靠模式。锁屏/系统杀进程可能暂停，UI 必须如实提示。没有真正的自动 MediaStore 监听；Native Agent 可在后续补齐。任何文件选择路径可能返回系统处理的字节（如 GPS EXIF redaction），必须用实际设备/文件 hash 证明采集保真，不以传输 hash 代替采集保真。

## 10. Cloudflare / 本机运维

### 10.1 Cloudflare 配置顺序

1. 配置 zone、Pages 生产/preview、独立正式域名；前端只打包公共配置（API URL、协议版本）；生产环境锁定发布分支、人工审核和最小 deploy token；禁止生产 API 允许 preview origin。
2. 先创建 API 的 Access app、白名单、Passkey 和 session 策略（初值 24h，可配置）、记录 team URL/AUD。为管理员准备额外恢复 passkey；测试不在白名单的用户。不要在 Access 尚未配置时公开 Tunnel route。
3. Mac 安装官方 `cloudflared`，使用 locally-managed 或 remotely-managed tunnel（二选一，以真实配置为准）；服务映射 localhost，默认 catch-all 404；开启 Protect with Access，固定 AUD。`cloudflared` credentials 只存受保护本地路径，不提交仓库。
4. 配置 Access preflight response 和 CORS；验证 Android Chrome/安装式 PWA 登录、退出、Session expiry、顶层回跳、跨域 Cookie；禁止任意 open redirect。API 仍验证 JWT，应用内部不依赖 CF headers 的未验证身份。
5. API/media Cache Rules bypass；origin `Cache-Control: private, no-store`；不使用 CF Image Transformations、Stream、R2 或 Pages assets 承载私人照片。Pages 静态哈希资源 long-lived immutable，HTML/SW revalidate；先核对 Pages 自有缓存策略，避免错误覆盖/Service Worker stale。静态 CSP（仅 self scripts/styles 或有审查的 hash；connect-src 仅 API/必要 bootstrap，禁止 object/base/frame；需要 Blob preview 时仅相应 media/img 允许 blob；禁第三方 analytics）；frame-ancestors none、Referrer-Policy no-referrer、nosniff、限制 Permissions-Policy。CSP 不能防止 CF 修改其自身提供的 HTML/headers。
6. API body limit 32 MiB + framing/header（低于常见 CF plan 100 MB 限制），timeouts、rate limits、max active uploads、quota，chunk 数和 manifest 大小；CF 当前限制/计划应在上线前查实际 dashboard/文档。低速请求需小 chunk 与可重试。配置日志不记录 request bodies、Cookie、Authorization、secret headers、敏感 URL。Cloudflare 正常仍能看到 traffic metadata/Access identity。
7. CDN 条款对大量媒体/视频分发可能有限制；本设计仅 Pages 静态用 CDN，API 不缓存且私人、低流量。仍须核对 Tunnel/代理/套餐适用条款，不能保证 no-store 自动豁免；如果不允许或需要高吞吐，再考虑合规付费服务/其他通道（用户仍不希望手机跑 VPN）。

本地 tunnel YAML（仅示意，不含 secrets；如用 remote-managed tunnel 则在 Dashboard 配置）：

```yaml
tunnel: <TUNNEL_UUID>
credentials-file: <LOCAL_SECRET_PATH>
ingress:
  - hostname: api.example.com
    service: http://127.0.0.1:8080
    originRequest:
      access:
        required: true
        teamName: <TEAM_NAME>
        audTag:
          - <API_AUD>
  - service: http_status:404
```

### 10.2 Mac 运行与观测

- 通过本地 CLI 初始化 instance、密钥、卷 identity、SQLite、allowed principals、目录权限；提供 `doctor`、`status`、`verify`、`rotate-keys`、`export-receipts`、`reconcile` 等命令，危险操作显式 confirm。配置文件包含路径/限额/issuer/AUD/origin，不含 key material、Apple 密码、CF secrets。生产配置缺失 fail startup，不默认 mock auth 或 0.0.0.0。
- LaunchDaemon/LaunchAgent 分工以 POC 决定（FileVault 与 user session 约束）；Importer/Reader 由已授权登录用户的 LaunchAgent 驱动。Mac 自动开机/网络恢复、睡眠配置和 UPS 可选；不关闭安全特性来换 uptime。独立 Receiver 与 Photos import job backlog。
- 日志只记录 timestamp、opaque request/upload ID、stage、计数、字节、error code、latency；不记录原名、内容 hash、EXIF、照片/视频、密码、私钥、signed URL、Access JWT/headers。无远程遥测。可在 Mac 本地看队列长度、未确认数量、CAS 空间、最后 scrub、import uncertain、auth failures、tunnel health。告警不含私人数据。
- 运维 runbook：Session/设备撤销、密钥轮换/失陷、CF outage、Mac reboot/卷丢失、SQLite 恢复、孤儿对象、Photos 权限/配额、iCloud verify、生产 rollback。单一 Mac 故障期间 PWA 不能承诺上传完成；独立副本和还原演练是推荐上线条件。

## 11. 实现栈与仓库约定

默认单仓库，组件分离、独立构建和发布。优先减少第三方依赖，而不是为了共享代码引入 Rust/跨平台 FFI。Swift 端需确定当前工具链/最低 OS；仅 macOS runner 能实际验证 PhotoKit/Secure Enclave。Linux 可跑 Web、协议 fixture 和 mock tests，不能冒充真机验证。

```text
home-photo-vault/
  AGENTS.md
  DESIGN.md
  docs/
    adr/                  # architecture decision records
    threat-model.md
    protocol-v1.md        # frozen wire schema and test vectors
    runbook.md
    poc-results.md
  apps/web/               # Svelte + TypeScript + Vite + PWA
  apps/android-agent/     # optional, not built by MVP
  services/mac/
    Package.swift
    Sources/
      VaultProtocol/      # types, canonicalization, protocol adapters
      VaultStorage/       # ledger, CAS, recovery, quota
      VaultCrypto/        # audited crypto-library adapters only
      VaultReceiver/      # HTTP + JWT, no Photos imports
      VaultAdmin/         # local CLI only
      VaultImporter/      # independent signed app/helper
      VaultReader/        # optional, disabled by default
    Tests/
  packages/protocol/      # OpenAPI, JSON schemas, golden fixtures
  tests/
    interop/              # TypeScript <-> Swift known-answer tests
    fault-injection/
    security/
    e2e/
  deploy/
    cloudflare/           # placeholders and instructions
    launchd/              # templates, not auto-installed
  .github/workflows/
```

候选依赖：WebCrypto + 审查后的 HPKE 库、incremental SHA-256、Svelte/Vite；Swift CryptoKit、Vapor、成熟 Swift JWT validator、SQLite 系统库/经过审查的 wrapper（如 GRDB）。不要在选型前假设 API 存在；Phase 0 记录依赖版本、许可证、维护状态、API/平台验证、锁文件。若采用其他库或语言，先 ADR 并证明不扩大 TCB 或运行复杂度。默认从零构建，不 fork Skykeep；可以研究其 MediaStore/WorkManager 设计，若复制 GPL-3.0 代码，须先明确许可证义务和分发策略，不能无意带入其私有 Apple 协议或广泛权限。项目自身许可证由用户决定，不自行承诺开源。

### 11.1 研发规范

- Monorepo 中以 `DESIGN.md` 与冻结后的 `docs/protocol-v1.md` 为准；`AGENTS.md` 对所有 agents 生效。修改协议、安全模型或删除策略需 ADR + 明确批准；禁止把 TODO/fake/mock 当 production 实现。
- 开发环境仅使用合成照片、fake JWT/JWKS、fixture keys、mock PhotoKit；生产 target 不含 auth bypass/dev endpoints，CI 验证 release 构建。测试 keys 不能被生产接受；所有 secrets 由本地操作者管理。
- 独立 Implementation、Privacy/Security、Reliability、Adversarial Test、Release Review agents。实现者不得独自批准安全边界修改；独立审查需指出文件/行/可复现证据、影响、fix 和剩余风险。Agent 不可因测试失败而降低断言、忽略错误或扩大权限。
- CI：TypeScript lint/typecheck/unit/build、依赖与 license 审查、Swift build/test、协议 KAT/跨语言测试、API contract、故障注入、浏览器 E2E、secret scanning、SBOM、静态数据流/危险 API 扫描。锁定依赖和 CI Actions SHA，生产发布人工 approval；CI 无 Apple Account 或真实图库权限。真实 macOS/TCC 测试由操作者在隔离测试图库完成，真实结果另行签署记录。
- 仅批准的部署账号有 CF Pages 生产发布权限。Preview 不具生产 API 凭据/允许 origin。禁止 agent 自动部署 Tunnel、修改 Access policy、进入真实 Photos library、旋转/删除真实 keys 或擦除数据。

## 12. 测试计划与发布门槛

所有测试都要区分 `PASS`、`FAIL`、`NOT RUN`、`BLOCKED`，记录环境/版本/命令/结果；不能用 mock success 代替真实平台能力。每个阶段先建立自动化 regression fixture，再实现或修复。以下为最低标准。

| 类别 | 必测案例 / 验收 |
|---|---|
| Cryptographic interop | RFC 9180 KAT；TS 生成 → Swift 解封，Swift 生成 → TS 解封；WebCrypto/CryptoKit AES-GCM bytes、AAD、nonce endian、tag 长度；ECDSA P1363 + JCS；真实 key pin、轮换/错误 pin；篡改 envelope/AAD/tag/key/index/owner 必须失败；unknown version/suite reject。 |
| Nonce / epoch | 断网 ACK 丢失后 replay；多 tab、worker crash、浏览器刷新、进程 kill、OPFS 丢失、未知 retry state、epoch 并发；验证同一 key/nonce 只 Seal 一次，新 epoch 新 key；随机源错误 fail closed；download cache 丢失新 session。 |
| Auth / privacy | 缺 token、伪造 JWT、错 AUD/issuer/alg、过期/nbf/unknown kid、JWKS 轮换/不可用；IDOR/跨 owner、service token 读图库被拒、Origin/CSRF/OPTIONS/preview、session revoke、路径 normalization；确认 CF 可见 payload/headers/URL 中无原图/metadata/hash/receipt 明文；无敏感日志、无第三方网络请求。 |
| Reliability | 在每个 fsync/rename/transaction/receipt 之间 kill；磁盘满、挂载卷消失、DB busy/corruption、权限撤销；chunk reorder/duplicate/missing/conflict、server restart、browser reselect/source changes、partial HTTP body、重复 commit、并发相同文件；确认无 false DURABLE、无丢失失败记录、无覆盖/删除已确认对象。 |
| PhotoKit real Mac | 独立测试用户/图库、add-only 请求及读/改失败验证（使用合成 sentinel；不可在生产图库做负面破坏性试验）；Importer 无网络监听、Receiver 无 Photos 权限；导入 success/failure、crash ambiguous、锁屏、用户退出、重启、FileVault、iCloud 离线/配额满。若 add-only 无法支持所需导入则保持手工导入路径。 |
| Media corpus | 合成 JPEG/PNG/HEIC、GPS EXIF、旋转/时区、同名不同内容、RAW、Motion Photo、HDR 4K/大视频（生成大文件 fixture）、unsupported、零字节、恶意名称。采集原始 hash、CAS hash、Photos export hash 分开记录；任何格式不能假定无损。 |
| Browser | Android Chrome 普通 tab/安装 PWA，目录权限/重新授权、picker GPS redaction、网络切换、重载、离线、storage quota/eviction；iOS/Desktop 可选；未扫描文件不能显示已备份；API offline、auth expiry/403/302/HTML、版本更新不中断错误状态。 |
| Operations | CF actual tenant Access enrollment/renew/logout/CORS、tunnel protected + no cache、非白名单无法访问；启动失败时无 fallback auth；Mac 真实 reboot、备份/恢复练习、独立 receipt verifier、独立设备 iCloud 验证。 |
| Performance | 真实设备 1/4/8/16/32 MiB chunks，前景/弱网/锁屏；测 p50/p95 throughput、峰值 RAM、CPU/电量、重复传输字节、磁盘写放大、空闲 reserve；4 GiB+ 视频无需全文件入 RAM；先用 localhost 和 synthetic network 再实际 CF。 |

### 12.1 关键 invariants（必须可测试或可审计）

- I01：Never modify/delete source media or existing Photos assets.
- I02：Never overwrite/delete a committed CAS original through any network route, retry, migration or automated cleanup.
- I03：No DURABLE receipt unless full bytes were independently verified, durably published and ledger committed.
- I04：No acknowledged chunk before its durable bytes and ledger entry; duplicate requests are idempotent and never overwrite.
- I05：Never discard an unverified/failed task silently. UI exposes incomplete/blocked/unknown state.
- I06：No key/nonce reuse for AEAD sealing; no old encryption epoch reuse after uncertain state; no unauthenticated plaintext commit.
- I07：No credentials, plaintext media or sensitive metadata/hash in CF transfer, logs, URLs, analytics, CI or agent context (except local trusted processing / explicitly selected official Apple path).
- I08：Every resource belongs to one authenticated principal; every operation checks scope and ownership; no cross-owner dedup existence leaks.
- I09：No Photos permissions for Receiver; no silent readWrite fallback; Reader opt-in only. No Apple credentials in this application.
- I10：IMPORTED != CLOUD_VERIFIED; iCloud status unknown unless independent evidence; import ambiguity is explicit, not blindly retried.
- I11：Failures/restarts/storage pressure do not manufacture successful state; repair must preserve committed data and audit history.
- I12：Production must fail closed on missing auth/key config, invalid pin, unsupported protocol/permissions, unknown response, incomplete verification. No dev bypass shipped.
- I13：Never expose plaintext thumbnails, metadata or original downloads via CF; API no-store; browser code distribution trust is explicitly accepted and documented, not claimed away.

Use model-based/property-based tests for upload/commit state machine and retry/recovery sequences. A small TLA+/PlusCal model of chunk accept, file publish, DB commit, receipt issue and crash recovery is optional but valuable; it is an abstraction, not a substitute for real filesystem tests. Use negative tests for all denied capabilities; avoid destructive testing on user data.

## 13. Roadmap / delivery gates

| Phase | 内容 | Exit criteria |
|---|---|---|
| 0 — Feasibility / ADR | 锁定 toolchain & dependencies；POC CryptoKit HPKE + WebCrypto，Secure Enclave headless；PhotoKit add-only；Android picker 保真；CF Access PWA/CORS/Tunnel；明确 deployment prerequisites。 | 记录实际环境与结果；无法测试的平台标 NOT RUN，给出可运行 harness；关键未解 blocker 不进入 production。 |
| 1 — Local storage core | Mac CAS/SQLite、状态机、mock auth/PhotoKit（test only）、CLI、fault injection、synthetic fixtures。 | 独立 hash、no-overwrite、durability ordering、crash reconciliation、no false receipt；测试通过。 |
| 2 — Encrypted transport | Frozen protocol-v1/schema/fixtures、HPKE/AEAD/epoch、signed receipt、HTTP Receiver、encrypted read-back。 | TS/Swift interop、nonce/retry、access owner/limits、large file/negative tests；API wire capture 无媒体明文。 |
| 3 — PWA + Access | 手动多选、队列、进度、暂停/恢复、Mac 原图下载、CF Pages/Access/Tunnel 配置模板。 | Android 真机或明确人工验证记录；Session 恢复、offline/reload/large file，preview/unauthorized 拒绝。 |
| 4 — PhotoKit importer | 独立 app 权限、import intent/reconciliation、真实测试图库；独立云验证工具/操作说明。 | add-only POC 通过才能自动导入；否则保留 manual import；绝无修改/删除既有图库；CLOUD_UNKNOWN 正确。 |
| 5 — Hardening / pilot | 独立审查、备份/restore 演练、实际 CF 条款和限制核对、签名 release、operator runbook。 | 所有 MVP security gates PASS，平台未验证项不得标生产可用；用户明确批准实际部署。 |
| 6 — Optional enhancements | 目录增量、Gallery reader、加密 thumbnail/media streaming、Native Agent、离线 recovery key、独立副本自动化。 | 各自 ADR、权限和威胁模型更新、独立 gates；不得以新增功能破坏 I01–I13。 |

Phase 0–4 的可部署 MVP 可以只包含 CAS + 手工 Photos import（当 add-only POC 尚未通过）；自动 Photos 导入是受控功能，不降低 CAS 备份安全。先验证功能，再扩大自动化。无任何阶段承诺纯 Web 无人值守；如用户实际需要自动备份再实现 Native Agent。

### 13.1 Release checklist（production）

- [ ] Threat model / protocol review independently approved; I01–I13 mapped to tests.
- [ ] No production secrets/photos/Apple credentials in code, artifacts, logs or CI; dependency/SBOM/secret review complete.
- [ ] Real browser/Mac/CF tests recorded with actual versions, not inferred from docs.
- [ ] Crypto KAT/interoperability and signed receipt negative tests pass.
- [ ] Crash/fault injection, no-overwrite, restore and corrupt/missing detection pass.
- [ ] Access/Origin/AUD/ownership/service-token boundaries, no cache, tunnel-only ingress verified.
- [ ] File permissions/volume identity/backup retention/space policy configured.
- [ ] Independent backup target and restore tested, or single-disk risk explicitly acknowledged.
- [ ] Photos automation disabled unless verified add-only; cloud state accurately represented.
- [ ] Operator reviews deployment and approves real resources/credentials, no automatic deployment.

## 14. Open questions / decisions required before production

| 问题 | 默认处理 |
|---|---|
| macOS 版本与 add-only behavior | POC; unsupported => manual import. 不自动申请 readWrite。 |
| Secure Enclave 与 HPKE 互操作/权限 | POC; 若不兼容，提交 ADR 让用户选择兼容的 Keychain software key 或其他受审查标准实现。 |
| 真实 Android 文件采集是否保真 | POC；无法保证时 UI 明示，考虑可选 MediaStore native agent。 |
| 存储容量、外置卷、保留策略 | 默认不删除、达到 quota 暂停；用户配置独立备份与恢复目标。 |
| CF Access Passkey/PWA Cookie 与 CORS | 实际 tenant/浏览器验证；不降级为公网未认证接口。 |
| 代理媒体政策/吞吐 | 上线前核对 CF plan/ToS；大量视频不能假设免费或 no-store 必然允许。 |
| 读取的范围 | MVP 自己的 CAS + 官方 iCloud 网页；全图库 reader opt-in，有 readWrite TCC 风险。 |
| 客户端真正的自动化 | 用户决定是否需要 Native Agent；不把 periodic sync 当保证。 |
| 协议审查 | 设计 v1 framing 是候选，需要冻结 schema、负例和交叉实现 review；未完成之前不能视作生产加密方案。 |

## 15. 官方参考资料（2026-12-31 核查的入口）

以下是设计能力的依据，不代表本项目已经实现或实测。平台文档会变化，Phase 0 必须以实际 SDK/浏览器/Cloudflare tenant 复核。

- [Cloudflare Access — Passkeys](https://developers.cloudflare.com/cloudflare-one/integrations/identity-providers/passkeys/) — enrollment, policies, session revocation.
- [Cloudflare Access — Managed OAuth](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/managed-oauth/) — optional native/CLI authentication.
- [Cloudflare Access — CORS](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/cors/) — credentialed fetch and preflight.
- [Cloudflare Access — Validate JWTs](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/validating-json/) and [Application token](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/application-token/).
- [Cloudflare Tunnel — Origin parameters](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/configure-tunnels/origin-parameters/) — Protect with Access.
- [Cloudflare Pages — Custom domains](https://developers.cloudflare.com/pages/configuration/custom-domains/) and [Limits](https://developers.cloudflare.com/pages/platform/limits/).
- [Cloudflare Error 413](https://developers.cloudflare.com/support/troubleshooting/http-status-codes/4xx-client-error/error-413/) and [Service-Specific Terms](https://www.cloudflare.com/service-specific-terms-application-services/) — plan limits/media policy; verify applicability.
- [Apple — PHAccessLevel](https://developer.apple.com/documentation/photos/phaccesslevel), [PHAssetCreationRequest](https://developer.apple.com/documentation/photos/phassetcreationrequest), [addResource](https://developer.apple.com/documentation/photos/phassetcreationrequest/addresource(with:fileurl:options:)), [PHAssetResourceRequestOptions](https://developer.apple.com/documentation/photos/phassetresourcerequestoptions).
- [Apple — CryptoKit HPKE](https://developer.apple.com/documentation/cryptokit/hpke) and [Secure Enclave key protection](https://developer.apple.com/documentation/security/protecting-keys-with-the-secure-enclave).
- [RFC 9180 — HPKE](https://www.rfc-editor.org/rfc/rfc9180.html), [RFC 8785 — JCS](https://www.rfc-editor.org/rfc/rfc8785.html), [Web Cryptography API](https://www.w3.org/TR/webcrypto/).
- Further platform references to verify during POC: [File System Access](https://developer.chrome.com/docs/capabilities/web-apis/file-system-access), [Periodic Background Sync](https://developer.chrome.com/docs/capabilities/periodic-background-sync), [Android MediaStore](https://developer.android.com/reference/android/provider/MediaStore).

---

**设计状态**：这是完整的实现基线与验收规范，不是已实现产品、已冻结线协议、安全审计证明或真机测试报告。未执行实际 Cloudflare 配置、macOS PhotoKit/Secure Enclave 验证、Android benchmark。所有 placeholder、默认配置与 POC blockers 必须在部署前处理；不允许 agent 自动把未验证假设转写成事实。
