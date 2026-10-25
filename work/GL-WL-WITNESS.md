# gl268 上胜/负两发的分歧点：witness 页归属判据（不是二进制）

生成 2026-10-25 15:25。三发都是 gl268（`cc06729b`），同字节、同阶段、同 target 族。

## witness 判据（main.c:583-591）

```c
f     = kpageflags_flags[4];   /* page->flags */
slab  = (f >> 7)  & 1;         /* 0x80  */
buddy = (f >> 10) & 1;         /* 0x400 */
hit   = chead && !slab && !buddy && !nopage;   /* chead = bit15 = 0x8000 */
```

⇒ HIT 的唯一形态是 **flags = 0x8000**（PG_head 置位、slab/buddy 清零）= 那页此刻是一个活着的
order-2 compound head（我们的 mm_struct slab 头）。MISS 的两种形态：
`0x0400` = 这页此刻是空闲 buddy 块；`0x8080` = 已经变成 slab。

## 观测（8 次 witness 检查跨三发）

| 运行 | 检查 1 | 检查 2 | 检查 3 | 检查 4 | 检查 5 | 结果 |
|---|---|---|---|---|---|---|
| shot2 04:01 | 0x8080 MISS(slab) | 0x0400 | 0x0400 | 0x0400 | 0x0400 | 全 MISS → `cred pair never closed (cred=0 real=2000)` |
| shot5 12:37 | 0x0400 | 0x0400 | **0x8000 HIT** | — | — | route won → `cred pair now match` → **胜** |
| shot6 12:44 | **0x8000 HIT** | — | — | — | — | **胜** |

- 分布：`0x0400` 6/8、`0x8080` 1/8、`0x8000` 2/8。
- shot2 的 5 次检查后 `witness[W2: real_cred (fresh page)]: page ... is NOT ours -- REFUSING to ignite
  on it (retry_write_stage will retry)`，route 一次都没 enter（日志里没有 `mcast route enter`）。
- shot5 的 HIT 页 `ffffff8002858000` 与随后 `mcast route enter ... page=ffffff8002858000` 是同一页。

## 这条排除了什么

1. **不是二进制**：三发同哈希，胜负有别。
2. **不是 target/形状/闸门取值**：三发的 `store bytes` 都是 `b8 ca b7`（byte2=0xb7 奇，页闸门放行），
   `prepare_kernel_page ok attempt=1` 都成功。
3. **不是"抢不到页"**：`0x0400` 表示页成了空闲 buddy 块 —— 我们抢到过它，但检查时它已经回到 buddy。
   ⇒ 这是 **检查时刻与 slab 生命期的关系**，不是分配抽签。

## 待核的唯一线索

同一行 `[spray] reclaim: ... pool(held=0 seed=0 rel_pairs=0)`：
- gl268 / gl269 全部是 `pool(held=0)`；
- 旧 build `afu_comm_4733` 是 `pool(held=1040 seed=0 rel_pairs=40)`，前面还有
  `[spray] order-2 pool: held 1040 frag blocks across 40 pairs (presteal=1)`。

`util.c:40` 写着 `GHOSTLOCK_PRESTEAL=1 default`，但当前两发 `held=0` 且没有 `order-2 pool` 那行 ——
先核清 "presteal 在当前配方里是否真的打开、以及 held=0 是没抢到还是被释放"，
这决定 HIT 能不能从 25% 变成可控；在那之前不许把它记成概率。
