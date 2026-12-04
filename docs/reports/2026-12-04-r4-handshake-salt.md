# R-4 每部署随机 PBKDF2 盐与跨版本兼容矩阵（2026-12-04，v0.17.0）

## 背景

评审 R-4：PBKDF2 使用固定全局盐 `boltkvm-psk-v1`，针对某次握手捕获的口令预计算可在其它部署复用。原计划「随下次协议升级」，应用户要求当日实施。版本 0.17.0，已本地部署两端（mini M4 Pro 被控端 / Pro M5 Pro 主控端，deploy-app.sh + install-app.sh，签名身份未变、TCC 保留）。

## 设计

- 每部署 16 字节随机盐，存于 `~/.boltkvm-key` 第二行（0600 保持）；`writeNewPassword`/`ensureKey`/`keygen` 写入，老文件升级后首次服务启动时由 `ensureSalt` 追加生成。
- 认证挑战载荷 32B → **48B（nonce32 + salt16）**，长度即版本判别：盐不需要保密但必须在响应前到达，这是扩展 challenge 而非新增协议包的原因。
- 客户端在握手时用收到的盐派生密钥（原始口令 + challenge 盐 → PBKDF2 60 万次迭代）；无盐（32B）回退固定盐。
- **双路接受**：服务端对新客户端（盐化密钥 × nonce32 MAC）、旧客户端（固定盐密钥 × 整载荷 48B MAC——旧实现把整个载荷同时当 MAC 输入与 HKDF 盐）、及其它候选逐一常数时间比较；命中的候选携带各自的 **transportSalt**，会话密钥/X25519 升级全部用它派生——否则 authOk 后密文立即失配。
- 静态 256 位密钥与口令短语路径不经拉伸，challenge 保持 32B，行为与指纹完全不变。
- 盐无法持久化时回退固定盐并记日志（保持旧安全级别，不阻塞认证）。
- 兼容矩阵（四种组合全部可认证）：新+新盐生效；旧客户端+新服务端走兼容路径（日志标注）；新客户端+旧服务端回退固定盐；旧+旧不变。

## 真机验证（loopback + 雷雳桥）

| 用例 | 结果 |
|---|---|
| 新客户端 + 新服务端（口令路径） | `auth: key accepted via per-deployment salt`；两端指纹一致（盐化派生）；X25519 升级；60 帧解密正常【事实】 |
| 0.16 客户端 + 0.17 服务端 | `auth: key accepted via legacy fixed salt (pre-0.17 client)`；旧客户端 auth ok；78 帧解密正常（transportSalt=整载荷对齐）【事实】 |
| 0.17 客户端 + 0.16 服务端 | 32B 载荷回退固定盐；两端指纹一致（`AA29 9E9C 65C3 41E9`）；82 帧解密正常【事实】 |
| 0.17 部署对静态密钥冒烟（雷雳桥） | 指纹不变 `67AA 1E18 F2DD E3EF`（静态路径不受影响）、auth ok、174 帧 0 失败【事实】 |
| 错口令 | 单元级 E2E 拒绝（EACCES）【事实，见 TransportSafetyTests】 |

## 单元测试

`swift test` 136 项 / 1 skip / 0 failures。新增：challenge 32B/48B 编解码与非法长度拒绝（ProtocolTests）；盐感知派生矩阵、静态/口令短语忽略盐、writeNewPassword 盐行 + resolveAuthKey 一致性、ensureSalt 幂等与静态文件跳过（KeygenTests）；authenticateServer 三分支 socketpair E2E（TransportSafetyTests）。

## 边界与安全语义

- `--key`/`$BOLTKVM_KEY` 直传口令的部署（无 key 文件）不产生盐，保持固定盐级别——默认部署形态（应用托管 `~/.boltkvm-key`）不受影响；文档已注明。
- 兼容路径是**安全降级容忍**：旧客户端命中固定盐候选时安全性与升级前相同，服务端日志可见（`legacy fixed salt (pre-0.17 client)`），两端同版后自动消失。
- 跨版本混连可认证，但旧端面板指纹按旧派生显示（同版即一致）；README 中英同步改写。
- 固定盐字符串保留为空盐参数的回退值；盐改变/迭代数改变仍会改变派生密钥（指纹可见）。
- 原始日志未入库；复跑命令见上文矩阵表（地址以「雷雳桥 / loopback」指代）。

## R-4 状态：完成

open-items 第 5 节 R-4 已关闭；至此 2026-12-04 评审登记的 R-1/R-2/R-4/R-6 完成，R-3 随 R-2 落地后重估，R-5 因无对应硬件 blocked。
