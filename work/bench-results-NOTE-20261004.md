# bench-results.csv 阅读警告（2026-10-04 19:1x）

19:04（sync.sh 修复提交）之前的所有行：`recipe` 列**名不副实**——sync.sh 硬编码 canonical，
`exp-*` 派生配方的键从未到达 payload（asset 里始终是 canonical 的 18 键）。
这些行请按 `recipe=dace-5.15.144.env` 读。19:04 之后的行才真正携带派生配方。
二进制列（runner sha）不受影响：gl188/189/190/191 的二进制改动（100M consumer 窗、
W2b repair、init_task 守卫）都是真实的。
