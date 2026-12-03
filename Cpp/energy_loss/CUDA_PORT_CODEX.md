# GPU 版移植到 codex/pde（caaaa007）的计划

目标：让 GPU 版跑出 `codex/pde` 分支提交 `caaaa00`（即 caaaa007 文件夹）的物理，
并像第 1–9 步一样逐位（bitwise）复现该分支的 CPU 求解器。
现有 GPU 代码（`claude/pde` 的 `a86f2d1`）复现的是 2026-11-17 分叉后 `claude/pde` 的 CPU 物理，见 `CUDA_PORT.md`。

## 需要先定的三件事

1. **分支基础（推荐：从 codex/pde 新开分支）**
   从 `origin/codex/pde`（`caaaa00`）新建分支 `claude/pde-codex`，用
   `git checkout claude/pde -- <路径>` 把 `cuda/`、`test_cuda.cu`、`main_cuda.cpp`、`compare.py` 和 Makefile 里的 CUDA 部分搬过来，再逐个改。
   不要直接合并两个分支：`spatial_solver`、`momentum_solver`、`nuclear_solver` 两边都大改过，冲突多，
   还会把 `claude/pde` 的 CPU 加速混进 codex 的 CPU 代码，改变它的结果。
2. **逐位相等的原则（推荐：除 pp 连续模型外都逐位相等）**
   codex CPU 代码只加 `tables()` 导出接口，不改任何算术；GPU kernel 按 codex 的表达式顺序写。
3. **pp 连续损失模型无法逐位相等（推荐：接受容差）**
   `cr_pp` 的连续模型每步按密度现算 `std::log` / `std::expm1`。CUDA 的 `log`、`expm1` 与主机 libm 不保证同一结果（可能差 1 ulp），
   而这些值依赖每步的密度，不能预先在主机上算好。建议这一个算子用相对差 ≤ 1e-12（每步）的标准，并统计实际有多少格点逐位不同。
   另一条路是在 GPU 上实现正确舍入的 log/expm1，代价大，不推荐。pp 离散模型（Pythia 表）只有乘除法，可以逐位相等。

## 两个版本在算子层面的差别，以及 GPU 要做的事

| 算子 | codex 的 CPU 做法 | GPU 改动 |
|---|---|---|
| 源注入 | 只在 profile 非零的格点加 `dt*rate*w*profile` | kernel 跳过 profile == 0 的格点（否则 -0 会变成 +0，逐位不等）。小改 |
| 扩散 | CN–ADI，公式与运算顺序与现有 kernel 相同（显式半步、Thomas 前代/回代、ghost 规则） | kernel 不用改；只需在 codex 求解器上加回 `tables()`。注意 z 方向分块：nz≈200 时 32 行一块要 52 KB 共享内存，超过 48 KB 会退回到慢的旧 kernel，需改成 16 行一块或申请大于 48 KB 的共享内存 |
| 对流 | PLM 每个面现算 `dl = xc-xl`、`dr = xr-xc`，用除法 `(c-l)/dl`、`(r-c)/dr`、`(r-l)/(dl+dr)`；更新时除以 `R_center*R_width` 和 `dz`；不跳过速度全零的方向 | 主机导出每个面的 `dl, dr, dl+dr, xf-xc`（正负两侧）以及每格的 `R_center*R_width`、`dz`；kernel 改为除法形式；两个方向总是都算（与 codex 一致）。限制器、clamp、SSPRK2 平均、分裂方式都不变 |
| 动量（刚度） | 对数刚度上的 Van Leer PLM 守恒平移（remap，可跨多个 bin，clamp 到 ±n），与 CN 扩散做 Strang 分裂：remap(½shift) → CN → remap(½shift)；CN 系统全空间只有一个，右端项用共享面通量 `left*q[k-1]+right*q[k]` 写成；vA=0 时只做一次完整 remap | 新写 kernel。每个空间格点 (s,i,j) 一个线程；remap 需要一列 n 个 mass，放在与状态同布局的全局 scratch 里（按 k*plane 跨步，warp 内访问连续）；沉积顺序与 CPU 循环相同；CN 的右端项与前代在一次上行扫描中完成，回代写回 q。导出 `shifts[i*nz+j]`、`widths`、`left/right/multiplier/upper/inverse_pivot`、边界类型、`has_diffusion` |
| 核反应 | 产生项 `Σ (decay ? 1 : gas) * rate * q_parent`，再 `q = (q + dt*source) / (1 + dt*(gas*destruction + decay))`；Be10→B10 衰变；排序时把 Be10 放到 B10 前面；转移列表不再按 (parent, bin) 排序 | kernel 的运算顺序跟着改；CSR 每条转移加 `decay` 标记，每个 (s,k) 加 `decay` 速率；更新顺序从表里读，不用改 kernel 逻辑。仍满足“没有物种是自己的母核”，按 bin 并行和共享内存暂存可以保留 |
| pp 损失（新） | 只作用于质子。离散模型：每格从高刚度到低刚度，`q_j += gas*coef*q_k`（k>j，已更新），再 `/= 1 + gas*removal`。连续模型：每格从上往下，带 log-log minmod 的面因子 | 新写两个 kernel，每格一个线程，在 k 上顺序推进。离散模型 CSR 存 `incoming`，逐位相等；连续模型见上面第 3 点 |

主机端新增的内容（几何网格和嵌套加密、多相气体、5 种风剖面、4 种源剖面和刚度截断、自动 CFL 步长、网格面输出）
都在初始化阶段完成，GPU 只用它们生成的数组，**不需要 GPU 改动**；`main_cuda.cpp` 照抄 codex 的 `main.cpp`，只替换时间循环。

## 时间循环（GpuEvolver）的改动

- 每步顺序：source → diffusion → advection（到期）→ momentum（到期）→ nuclear → pp（到期）。
  前四个算子按物种独立、nuclear 和 pp 在所有物种之后，所以“所有物种一起做一个算子”仍与 CPU 的逐物种循环等价。
- 三个间隔：advection、momentum、pp，各在 `(step+1) % interval == 0` 时用主表，在最后一步不整除时用尾步表：
  - advection 尾步：同一份表换 dt，算法上等于 CPU 的 `dt * (steps % interval)`（乘法可交换，逐位相同）；主表 dt 是 `dt * min(steps, interval)`。
  - momentum 尾步：dt 不同时 shift 和 CN 系统都不同，要第二份 `DeviceMomentum` 表。
  - pp 尾步：第二份表；照抄 codex 的规则：`steps <= pp_interval` 或整除时没有尾步表，最后一步用主表。
- CUDA graph：按（advection、momentum、pp 是否到期）最多 8 种步型，首次用到时捕获；含尾步的最后一步直接发射。
  codex 默认配置是 dt = 40 yr、总时长 1e7 yr，即 25 万步、每步计算量小，graph 的收益会比第 9 步明显。

## 步骤与检查表

每一步都要求：所有已有测试仍通过，`make`/`make test`（CPU）不受影响，在本机 A2000 上逐位相等后再进行下一步。

| # | 内容 | 验证 |
|---|---|---|
| C0 | 从 `origin/codex/pde` 建分支 `claude/pde-codex`，搬入 CUDA 文件；本机用 MSVC 编译 codex 的 CPU 版和所有 CPU 测试 | codex CPU 测试通过 |
| C1 | 给 codex 的 diffusion、advection、momentum、nuclear、pp 求解器加 `const` 的 `tables()`；重写 `test_tables.cpp`，用表重建每个算子 | 每个算子与 CPU 逐位相等；加 `tables()` 前后 `cr_solver` 输出逐位相同 |
| C2 | `device_tables.cuh` 跟着新表改；上传往返测试 | 所有表逐位上传 |
| C3 | 源注入跳过零格点 | 与 codex 的稀疏注入循环逐位相等 |
| C4 | 扩散：kernel 不变，在几何网格上重测；z 方向分块按 nz 自动选行数 | 测试网格和默认 codex 网格逐位相等 |
| C5 | 对流改为除法形式、两个方向都算 | 54 种格式/风组合 + 5 种风剖面逐位相等 |
| C6 | 动量 kernel 重写（remap + CN Strang） | 4 种边界组合、shift 超过 1 个 bin 和负 shift、vA = 0、ZeroFlux 守恒、默认网格逐位相等 |
| C7 | 核反应加衰变和新的运算顺序 | 全网络（含 Be10、B10）、重排子集、默认网格逐位相等 |
| C8 | pp 离散和连续 kernel | 离散逐位相等；连续每步相对差 ≤ 1e-12，报告逐位不同的格点数 |
| C9 | GpuEvolver：三个间隔、尾步、8 种 graph；`main_cuda.cpp` 换成 codex 流程 | 照抄 codex 主循环的测试逐位相等（pp 连续模型除外） |
| C10 | 端到端：codex `model.cfg`（总时长缩短，例如 1e5 yr）的质子模式和网络模式，pp 关闭/连续/离散，多种气体剖面；用 `compare.py` 比较 | 逐位相同（pp 连续：≤ 1e-11） |
| C11 | 性能：在 codex 默认网格（约 140×200 格、60 个 bin）上重新测各算子耗时，调分块大小和 graph | 记录到本文件 |
| C12 | 3090 上编译、测试和长时间运行（原第 10 步） | 需要集群 |
| C13 | 新参数 `nuclear_interval`：核反应每隔若干基本步做一次，带尾步；CPU（main.cpp）和 GPU 同时改 | 默认 1 时输出不变；任意间隔下 GPU 与 CPU 逐位相等；记录精度随间隔的变化 |
| C14 | `nuclear_interval` 改为产生项的更新间隔：每 M 步重算并保存产生项，其余步用保存的产生项，破坏和衰变每步都做 | 同 C13；盘内 B/C 偏差消失 |

## 进度

| # | 状态 | 说明 |
|---|---|---|
| C0 | 完成（2026-12-02） | 见下方记录 |
| C1 | 完成（2026-12-02） | 见下方记录 |
| C2 | 完成（2026-12-02） | 见下方记录 |
| C3 | 完成（2026-12-02） | 见下方记录 |
| C4 | 完成（2026-12-02） | 见下方记录 |
| C5 | 完成（2026-12-02） | 见下方记录 |
| C6 | 完成（2026-12-02） | 见下方记录 |
| C7 | 完成（2026-12-02） | 见下方记录 |
| C8 | 完成（2026-12-02） | 见下方记录 |
| C9 | 完成（2026-12-02） | 见下方记录 |
| C10 | 完成（2026-12-03） | 见下方记录 |
| C11 | 完成（2026-12-03） | 见下方记录 |
| C12 | 未开始 | |
| C13 | 完成（2026-12-03） | 见下方记录；做法被 C14 取代 |
| C14 | 完成（2026-12-03） | 见下方记录 |

## 记录（最新在前）

- **C14（2026-12-03）。** `nuclear_interval` 改为"产生项冻结"：核反应每个基本步都做，只有产生项每 M 步重算一次。
  - 原因：C13 的脉冲式产生让盘内 B/C 偏高，最多 25%（间隔 180）。
  - 做法：
    - 第 n 步若 n % M == 0（从第 0 步开始），做完整的一步，同时把每个物种每个 bin 的 source 存下来。
    - 其他步只做 q = (q + dt·source) / (1 + dt·(gas·destruction + decay_rate))，用存下的 source。这与完整一步的最后一行是同一个式子。
    - M = 1 时每步都是完整的一步，输出与原来逐位相同。不再需要尾步求解器，C13 的 `nuclear_tail` 已删除。
  - CPU：
    - `cr_nuclear::Solver` 新增 `advance_recording(density, production)` 和 `advance_frozen(density, production)`。
    - `main.cpp` 在 M > 1 时多存一份与状态同样大小的产生项。
    - settings.txt 改为输出 `nuclear_production_step_yr`，去掉 `nuclear_loss_scheduled`（它不反映误差）。
  - GPU：
    - `DeviceNuclear` 新增 `prepare()`（分配产生项数组，布局同状态）、`apply_recording()`（原 kernel 多写一次 source）和 `apply_frozen()`（逐元素 kernel，分母和倒数沿用 C11 的表，divide()）。
    - GpuEvolver：核反应分为 Main / Record / Frozen 三种，graph 仍是 16 种。
  - 测试：
    - test_cuda 新增产生项冻结的算子测试：小网格 7 个网络 × 2 个 dt × 3 种气体路径（间隔 3），codex 网格 uniform 和 McMillan（间隔 4），并检查未 prepare 时拒绝运行。
    - 时间循环用例沿用 C13 的 7 个，改为新做法。
    - 全部逐位相等（pp 连续除外）。端到端 4 个配置 CPU 与 GPU 逐位相同。
  - 速度（A2000，网络，McMillan，codex 网格，单独运行）：
    - 间隔 1、10、60、180 分别为 21.8、15.7、15.2、15.0 ms/步，约 1.45 倍（C13 是 2 倍）。
    - 冻结步每次 4.1 ms，受访存限制：每个 bin 读 q、source、分母、倒数，写 q。
    - 试过两种改法，都更慢：分母当场重算再用 `__ddiv_rn`（5.3 ms），分母当场重算再读倒数（4.8 ms）。
  - 精度（2 Myr，与间隔 1 比较）：
    - 太阳位置 B/C 偏低：间隔 10 为 0.07–0.10%，60 为 0.76–0.85%，180 为 1.5–1.9%。z = 0.3 kpc 和 1 kpc 处几乎相同，与刚度关系很小。
    - Be10/Be9：0.007%、0.06%、0.16%。
    - 偏差来自两部分：从零密度开始时第一个间隔没有产生项（M·dt / 2 Myr，间隔 60 时约 0.5%），以及产生项平均滞后约 M/2 步（约 0.24%）。两者都随总时长增加按比例减小，长时间运行中会更小。

- **C13（2026-12-03）。** 新参数 `nuclear_interval`（默认 1），让核反应每隔若干基本步做一次。
  - CPU 一侧（codex 物理代码）：
    - `configuration`：读入、校验（≥ 1），写入 resolved.cfg。settings.txt 新增 `nuclear_interval`、`nuclear_step_yr`、`nuclear_loss_scheduled`（= nuclear_loss_dt × 间隔）。
    - `main.cpp`：与 pp 相同的调度。主求解器步长 dt·min(steps, 间隔)；steps 大于间隔且不能整除时，另建尾步求解器 dt·(steps % 间隔)，否则最后一步用主求解器。
    - README 的 Operator timesteps 一节写明新参数和下面的精度结果。
    - 间隔为 1 时，dt·1 == dt，调度与原来相同，输出逐位不变（C10 的 p1 复跑确认）。
  - GPU 一侧：
    - `GpuEvolver::Operators` 加 `nuclear_tail`，`Schedule` 加 `nuclear_interval`。
    - 步类型加核反应一项，graph 从 8 种增到 16 种。尾步求解器有自己的 `DeviceNuclear`（分母与步长绑定）。
    - `main_cuda.cpp` 同步修改。
  - 测试：
    - test_cuda 的 `cpu_loop` 照抄新的 main.cpp 循环。
    - 新增 6 个小网格用例：间隔 4 带尾步、5 整除、steps < 间隔、无风无 vA、混合物种配 pp 离散和 pp 连续。codex 网格新增一例：间隔 6/9，核反应 6 带尾步。全部逐位相等（pp 连续除外，≤ 9e-19）。
    - 端到端：4 个配置（p1；n3 uniform 间隔 10；n4 McMillan + radial_saturating 间隔 60；m3 混合 + pp 离散 间隔 7），CPU 与 GPU 输出、网格面、resolved.cfg、settings.txt 全部逐位相同。
  - 速度（A2000，网络模式，McMillan，2 Myr = 12500 步）：间隔 1 为 21.5 ms/步；间隔 10、60、180 分别为 11.7、10.9、10.7 ms/步，约 2 倍。CPU 的 codex 网格测试从 1213 降到 638 ms/步（间隔 6）。
  - 精度（同一组运行，与间隔 1 比较）：
    - `nuclear_loss_scheduled` 很小：间隔 10、60、180 分别为 0.002、0.013、0.038。
    - 太阳位置（R = 8.3 kpc，z = 0.01 kpc）的 B/C 偏差：间隔 10 为 +0.2% 到 +2.1%，60 为 +1.3% 到 +6.3%，180 为 +4% 到 +25%，随刚度增大。
    - 离开气体盘后偏差小得多：z = 0.3 kpc 处 |偏差| ≤ 0.5%（180 时 ≤ 0.9%），z = 1 kpc 处 ≤ 0.2%、1.4%、2.4%。
    - Be10/Be9 偏差：0.5%、2.3%、6.9%。
    - 原因：次级核每个核反应步才集中产生一次，之后在下一次之前扩散离开薄的气体盘。高刚度时 z 方向扩散的 CFL 数每个基本步已有 15.6。输出总是在核反应步之后写，所以盘内次级核偏高。
    - 结论：误差由盘内扩散时标决定，`nuclear_loss_scheduled` 不能作为判据。需要盘内 B/C 精确时，间隔应取 10 或更小。
    - 改进办法（未做）：每 M 步算一次产生率，然后每个基本步都按它注入和衰减，消除脉冲式注入。

- **C11（2026-12-03）。** 性能调优，结果不变：除 pp 连续外，所有输出仍与 CPU 逐位相同。
  - 测量方法：
    - 硬件：RTX A2000 8GB Laptop（sm_86，20 个 SM）。FP64 实测峰值约 57 G 次 add/mul 每秒（是 FP32 的 1/64），`__ddiv_rn` 约 7.8 G 次每秒，显存带宽 163 GB/s。
    - 工具：ncu 读不到性能计数器（ERR_NVGPUCTRPERM，需要管理员在驱动里打开），改用 nsys 取 kernel 时间、cudaEvent 计时、cuobjdump 看寄存器和 SASS。
    - 网格：codex 默认网格，140×200 格、60 个 bin。
    - 结论：在这类卡上，各 kernel 都受 FP64 指令数限制。只有两种办法有效：减少 FP64 指令，或减少访存遍数。
  - 改动（都保持逐位相同，CPU 一侧不变）：
    - **扩散**：
      - R 方向扫描把显式半步直接接到 Thomas 前向消元，少一遍全局读写：5.5 → 3.8 ms（10 个物种）。
      - z 方向分块大小改由设备属性决定：取每个 SM 能放下 3 个 block 的最多行数，block 用 SM 线程数的 1/3。sm_86 上是 20 行 × 512 线程，sm_80 上是 33 行 × 672 线程。
      - 扫描过 L = 4–32 和 64–512 线程，L = 20 / 512 最快：6.7 → 5.6 ms。Thomas 每行是一条串行依赖链，所以速度取决于每个 SM 同时驻留的行数。
      - `set_tile_lines` 现在接受 1–1024 任意值；新增 `launch_diffusion_vertical_tiled` 供基准测试用。
      - 合计 12.2 → 9.4 ms（10 个物种），1.28 → 1.06 ms（质子）。
    - **新文件 `cuda/fast_divide.cuh`**：除数固定时，先算好 y = RN(1/d)，a/d 改用 Markstein 修正 q = a·y、r = fma(−d, q, a)、RN(q + r·y)。
      - 依据：y 是正确舍入的倒数、q 在 1 ulp 内时，这个式子给出正确舍入的商，即与 IEEE 除法和 CPU 的结果逐位相同。`__ddiv_rn` 在自己的倒数迭代之后用的也是这一步。
      - 回退：|a| 不在 2^[−900, 900]、或 d 不在 2^[−40, 40]、或遇到 inf/nan 时，退回 `__ddiv_rn`。a = ±0 时直接返回按符号规则得到的 ±0。
      - 验证：独立程序比较了 3.4e10 组随机和边界操作数（全 1 尾数、2 的幂附近、零、次正规数、负除数），全部与 `__ddiv_rn` 逐位相同。test_cuda 新增 1.7e8 组的同类检查。
      - `-DCR_CUDA_PLAIN_DIVIDE` 可切回普通除法做对比。
    - **核反应**：
      - 分母 1 + dt(gas·destruction + decay_rate) 在构造时按 CPU 的运算算好，连同倒数存起来，与表的步长绑定。
      - 气体不同取值不超过 16 种时（uniform 气体只有 1 种），按"气体类"预先算好 (decay ? 1 : gas)·rate 和分母，每个转移项少一次乘法。否则分母和倒数按格点存储，额外占两份状态大小的显存。
      - 两条路径在测试里分别对照 CPU，都逐位相同；构造参数 `max_gas_classes = 0` 可强制按格点。
      - 结果：真实运行中 uniform 气体 13.1 → 8.6 ms，McMillan 13.1 → 10.8 ms。每格点 4997 个转移项，已接近 FP64 下限（约 6.4 ms 和 8.9 ms）。
    - **源**：改为与 codex main.cpp 相同的非零格点列表（thin_disk 只有 3960 / 168 万个非零），0.90 → 0.05 ms。
    - **平流**：除以 dl、dr、dl+dr、体积、宽度这些几何量都改用预先算好的倒数；VanLeer 限制器里两个数据量相除的部分仍用 `__ddiv_rn`。每次调用 81 → 67 ms；按 advection_interval = 60 平摊到每步约 1.1 ms。
  - 端到端（C10 的 12 个配置，每步 ms，C10 → C11）：
    - 网络：uniform 27.9 → 19.5，McMillan 28.0 → 22.2。
    - 混合：m1 11.7 → 8.9，m2 6.9 → 5.1。
    - 质子：1.40–1.96 → 1.08–1.62（例如 p1 1.60 → 1.28）。
    - 12 个配置重跑后与 C10 的 CPU 参考比较：全部逐位相同，pp 连续 ≤ 9.5e-17。网格面、resolved.cfg、settings.txt 也相同。
  - 没有改动的部分：
    - graph：每步只有十几次发射，回放与直接发射相差不到 1%。
    - 动量（每次 11 ms）和 pp（每次 4.2 ms）：每 180 步才执行一次，平摊后可以忽略。
    - 3090（sm_86，同样 1/64 的 FP64）上的结论应该相同。A100 的 FP64 快得多，瓶颈可能转到带宽，需要在 C12 实测。

- **C10（2026-12-03）。**
  - 12 个配置，都由 codex `model.cfg` 改出（`total_time_yr = 1e5`，dt = 160 yr，625 步：advection 尾步 25 步、momentum 尾步 85 步）。CPU 是从 HEAD 重新编译的 `cr_solver`（MSVC /O2），GPU 是 C9 的 `cr_solver_cuda`。
    - 质子：
      - p1：默认配置（uniform 气体、z_constant 风、pp 关）。
      - p2、p3：McMillan + CGM + local bubble，pp 连续、离散。
      - p4：Bronfferr、radial_saturating、snr 源、pp 离散、pp_interval 50。
      - p5：Nakanishi + CGM、z_linear、pulsar 源、pp 连续、pp_interval 70。
      - p6：不给 dt_yr（自动 dt，5429 步）、McMillan、pp 连续。
      - p7：无风且 vA = 0、McMillan、pp 离散。
      - p8：radial_constant、gaussian 源、Bronfferr + local bubble、间隔 25/40。
    - 网络：n1 默认；n2 McMillan + CGM + local bubble、radial_saturating、snr 源。
    - 自定义列表：
      - m1：O16、C12、Proton、B10、Be10，Bronfferr、z_linear、pp 连续。
      - m2：Proton、C12、B11，Nakanishi + local bubble、radial_linear、pp 离散、pp_interval 90。
  - `compare.py` 新增 `--bitwise`（要求每个值逐位相同，含 ±0）。pp 连续用 `--tolerance 1e-11`，其余用 `--bitwise`。另外逐字节比较 `R_faces/z_faces.bin`，以及去掉输出路径后的 `resolved.cfg`、`settings.txt`。
  - 结果全部通过：
    - pp 关闭或离散的 8 个配置，所有物种逐位相同。
    - pp 连续的 4 个配置，只有 Proton.bin 不同：相对差 2.4e-17–9.5e-17（p6 418 个值、其余 2–2.8 万个值，共 168 万）。m1 里的原子核逐位相同。
    - 网格面和两个文本输出全部相同。
  - 耗时（12 个 CPU 进程同时跑，CPU 时间偏大）：
    - 网络 625 步：CPU 约 570 s，GPU 19 s（循环 28 ms/步）。
    - 质子 625 步：CPU 20–28 s，GPU 1–2 s（1.4–2.0 ms/步）。
    - p6 的 5429 步：CPU 171 s，GPU 9 s。

- **C9（2026-12-02）。**
  - `cuda/gpu_evolver.cuh/.cu` 重写：
    - `Operators` 改为 diffusion 加 advection/advection_tail、momentum/momentum_tail、nuclear、pp/pp_tail 的指针，以及 pp 作用的物种序号 `proton`；空指针表示该算子关闭，与 codex main.cpp 的 `evolve_*` 和 `pp_loss_model` 对应。
    - 新增 `Schedule{steps, advection_interval, momentum_interval, pp_interval}`。每一步的选择照抄 main.cpp：`(n+1) % interval == 0` 用主求解器，否则最后一步用尾步求解器；pp 没有尾步求解器时最后一步用主求解器。
    - 尾步的处理：advection 尾步复用主表、只换成尾步求解器的 dt（dt 只是更新式里的一个因子，算术相同）；momentum 和 pp 的尾步各有一份设备表。
    - 一步的顺序：source → diffusion → advection → momentum → nuclear → pp（质子）。
    - `run(count)` 从上次停下的地方接着跑，跑过日程末尾会抛异常；新增 `step()`。
    - graph 按到期的主算子组合（adv | mom<<1 | pp<<2）最多 8 种，第一次用到时捕获；用到尾步的那一步（只有最后一步）直接发射。
    - `Profile` 新增 `pp` 一项。
    - 构造时检查：缺尾步求解器、或开了 pp 却没给质子序号，都抛 `invalid_argument`。所有 scratch 在捕获前分配好。
  - `main_cuda.cpp` 由 codex `main.cpp` 生成，只替换时间循环（以及不再需要的主机稀疏源表）。其余照抄：嵌套网格、`total_time_yr` 自动 dt、CFL 检查、pp 设置（离散核表路径相对配置文件）、`write_grid_faces` 等输出。保留 `CR_CUDA_PROFILE` 和计时输出，profile 输出多了 pp。
  - Makefile：所有 kernel 都已移植，去掉 `CUDA_PORTED_*`，`test_cuda` 链接完整的 `CUDA_SOURCES`；`cuda` 目标重新包含 `cr_solver_cuda`。
  - 测试（`test_evolver_all`）：CPU 参考 `cpu_loop` 逐字照抄 codex 主循环（稀疏源表、三个间隔、尾步、物种循环后 nuclear、最后 pp），求解器的构造也照抄 main.cpp。
    - 每个小网格用例还要求：直接发射、按不均匀的块分三次 `run`、`profile()` 三种跑法和 graph 回放逐位相同，并检查越过日程末尾会抛异常。
    - 小网格 13 个用例，覆盖：
      - 网络：间隔全为 1；3/4/5 带尾步；可整除；steps 小于间隔；无风；无风且 vA = 0。
      - 质子：pp 离散或连续，带尾步、steps 小于 pp 间隔、可整除；无风且 vA = 0。
      - 质子混在网络里（O16、C12、Proton、B10、Be10）：nuclear 加 pp 离散或连续。
      - pp 用放大 1e6 倍的气体，使每个 pp 步的损失约 0.1。
    - 小网格结果：除 pp 连续外全部逐位相等（ghost 也相等）；pp 连续的相对差 ≤ 8.7e-19。另检查缺尾步和缺质子序号会被拒绝。
    - codex 网格（McMillan + CGM + local bubble，z_constant 风 100 km/s，thin_disk 源，dt = 160 yr）：
      - 质子，间隔 6/18，50 步：pp 连续相对差 2.9e-19；Pythia 10 PV 表逐位相等。
      - 网络，间隔 6/9，20 步：逐位相等。CPU 每步 1206 ms，GPU 每步 54 ms。
  - 端到端：用 `cr_solver_cuda` 重跑 C1 的 5 个 codex_ref 配置。质子三个配置各 1000 步（advection 和 momentum 都有尾步）；网络两个配置各 200 步。
    - 33 个输出文件中 32 个与 CPU 逐字节相同（.bin、`R_faces/z_faces`、`resolved.cfg`、`settings.txt`）。
    - pp_continuous 的 Proton.bin 有 3 个格点不同，相对差 5.6e-28。
    - `CR_CUDA_PROFILE=1` 的结果与 graph 跑法逐字节相同。
  - A2000 上每步耗时：质子约 1.6 ms，其中 diffusion 1.31 ms；网络约 29 ms，其中 nuclear 13.8 ms、diffusion 12.2 ms、advection 平摊 2.0 ms。

- **C8（2026-12-02）。**
  - 新文件 `cuda/kernels_pp.cuh/.cu`：`DevicePp(Tables)`，`apply(state, species)` 只更新状态里的一个物种（main.cpp 的质子）。
    每个空间格点一个线程，j 最快，k 从最高 bin 往下走，与 CPU 相同，入射的母 bin 都已更新：
    - 离散：`q_k += (gas*coefficient)*q_parent`（CSR 原顺序），再 `q_k /= 1 + gas*removal_k`；与 CPU 一样每个格点都算（含 gas = 0）。
    - 连续：gas = 0 的格点跳过；面因子照抄 `face_factor`（log-log minmod、clamp 到 ±10、小指数时用 `1 + 0.5x`），
      `q_k += ((gas*coefficient)*f_(k+1))*q_(k+1)`，`q_k /= 1 + (gas*removal_k)*f_k`。每 bin 的常数 `expm1(lw)/lw` 在主机上用 CPU 的 libm 算好上传；
      设备上只有 `log(below/center/above)` 和 `expm1(-exponent)` 用 CUDA 的函数。构造时检查连续模型每个 bin 至多一个入射、且来自 k+1。
    - Makefile 的 `CUDA_SOURCES/HEADERS` 和 `CUDA_PORTED_*` 都加了这两个文件。
  - 测试（相对差 = 场内 max|GPU-CPU| / max|CPU|；ghost 和其他物种逐位不变）：
    - 小网格、3 个物种里的第 2 个、气体含零格点、dt = 3e7 yr（每步 removal 约 0.1）、平滑初值和含 ±0 的初值各 20 步：
      离散（合成核表）逐位相等；连续相对差 ≤ 3.7e-16，20 步后 629–692 个格点逐位不同。拒绝 bin 数不同的状态和越界的物种序号。
    - codex 网格、McMillan + CGM + local bubble 气体、dt = 28800 yr（160 yr × pp_interval 180）和 1e7 yr（损失很强）各 10 步：
      离散用仓库自带的 Pythia 10 PV 表（与 codex 刚度网格一致），逐位相等；连续相对差 1.1e-16（28800 yr，823 / 168 万个格点不同）
      和 6.7e-16（1e7 yr，47183 个格点不同），都远低于 1e-12。
  - A2000 上 codex 网格连续模型每个 pp 步 6.3 ms（pp_interval 默认等于 momentum_interval = 180，摊到每步很小）。

- **C7（2026-12-02）。**
  - 核反应 kernel 的结构不变（block = 相邻格点 × 刚度 lane，物种按表里的 `order` 依次更新、每个物种后同步，共享内存暂存），
    只改每个 bin 的算术为 codex 的写法：`source` 从 0.0 开始按转移表原顺序累加 `((decay ? 1 : gas) * rate) * q_parent`，
    再 `q = (q + dt*source) / (1 + dt*(gas*destruction + decay_rate))`。Be10→B10 也满足“没有物种是自己的母核”，
    `order` 把 Be10 排在 B10 前面，所以同一格点里 B10 读到的是已更新的 Be10，与 CPU 相同。
  - 测试（全部 0 个格点逐位不同，ghost 不动）：
    - 小网格，气体含零格点（那里只有衰变），初始含 ±0，dt = 1e-6 yr（碰撞为主）和 1e5 yr（衰变显著、碰撞很硬）各 20 步：
      全网络、He × 1.4、含 Be10/B10 的重排子集、反序网络、B10 + Be10（只有衰变转移）、Be10 单独（衰变 + 损失）、C12 单独（只有损失），
      并检查衰变转移恰好在同时选了 Be10 和 B10 时出现、Be10 排在 B10 前面；dt = 0 不动状态；拒绝物种数或 bin 数不同的状态。
    - codex 网格全网络、dt = 160 yr，各 10 步：model.cfg 的均匀气体 nH = 0.001，以及 McMillan + CGM + local bubble。
  - A2000 上 codex 网格 10 个物种每步 18.5 ms。核反应每个基本步都做，现在是网络模式每步耗时最大的一项（扩散 12.2 ms），留到 C11。

- **C6（2026-12-02）。**
  - 动量 kernel 重写（`cuda/kernels_momentum.cu`）：每个空间格点 (s, i, j) 一个线程，j 最快（合并访存），完全照 codex `Solver::advance` 的顺序：
    无刚度扩散时 `remap(shift)`；否则 `remap(shift/2)` → CN → `remap(shift/2)`。
    - remap：clamp 到 ±n、`floor` 取整、bin 质量 `q*width` 写到 scratch 行、q 清零，按 CPU 的 k 循环顺序向 dest、dest+1 沉积
      （Outflow 端丢弃、否则 clamp 到端点 bin），所以每个 q 累加的项和顺序都与 CPU 相同；Van Leer 斜率 `2*(left/(left+right))*right`。
    - CN：右端项（共享面通量 `left*q[k-1] + right*q[k]`）和前代在同一次上行扫描完成（值和运算顺序与 CPU 先建右端项、再前代相同），
      消元后的值存 scratch，下行回代写回 q。
    - scratch 与状态同布局（按 k 跨一个平面），由 `DeviceMomentum` 持有；新增 `prepare()` 供 graph 捕获前分配。`apply()` 不再是 const。
  - 测试（全部 0 个格点逐位不同，ghost 不动）：
    - 小网格、3 个物种、初始含 ±0、各 20 步：4 种边界组合；只有 remap（vA = 0）；只有 CN（无风，shift = -0）；无风且 vA = 0；
      多 bin 位移（-15 到 +17.6 个 bin，两种方向）在 outflow/outflow、zero-flux/zero-flux、只有 remap 的 zero-flux/outflow；
      超出网格的位移（-499 到 +585，clamp 到 ±n）两种。
    - ZeroFlux 两端时每格粒子数守恒（多 bin 位移 20 步，最大相对变化 8.5e-15）；拒绝刚度 bin 数不同的状态。
    - codex 网格、model.cfg 的 D0/δ/vA、两端 Outflow、dt = 28800 yr（160 yr × momentum_interval 180）：
      z_constant 风 10 个物种（位移 -0.21 到 0）、radial_saturating 风 1 个物种，各 10 步。
  - A2000 上 codex 网格每个动量步：1 个物种 4.1 ms，10 个物种 17.2 ms（momentum_interval = 180，摊到每个基本步不到 0.1 ms）。

- **C5（2026-12-02）。**
  - 对流 kernel 改成 codex 的算术：PLM 斜率 `(c-l)/dl`、`(r-c)/dr`、`(r-l)/(dl+dr)`（`dl+dr` 在 kernel 里相加），
    更新时 `/radial_volume[i]`、`/vertical_width[j]`，全部用 `__ddiv_rn`；限制器、clamp、SSPRK2 平均融合、分裂方式、ghost 规则不变。
    去掉了“速度全零的方向跳过”和对应的 `average_self` kernel：codex 总是两个方向都算，零通量会把 -0.0 变成 +0.0。
  - 测试（`test_cuda.cu`，全部 0 个格点逐位不同，ghost 也相同）：
    - 小网格：54 种格式/风组合（常数/PLM × 3 种限制器 × Euler/SSPRK2/分裂 × 混合风/只有 z 风/无风），2 个物种，初始密度含 ±0，1 步和 20 步；
      dt 覆盖（等于用该 dt 构造的 CPU 求解器）；dt = 0 不动状态。并检查无风时 CPU 确实把 139 个 -0.0 变成 +0.0，GPU 一致。
    - codex 网格：5 种风剖面（z_constant、z_linear、radial_constant、radial_linear、radial_saturating；100 km/s、参考 0.5 kpc、半角 5°），
      dt = 9600 yr（model.cfg 的 160 yr × advection_interval 60）和 6e4 yr 各 10 步，z_constant 9600 yr 用 10 个物种；
      另加 radial_saturating 300 km/s、半角 90°。初始密度含 ±0。
  - A2000 上 codex 网格、model.cfg 风、PLM VanLeer SSPRK2，每个对流步：1 个物种 15.9 ms，10 个物种 87 ms
    （advection_interval = 60，摊到每个基本步约 1.5 ms）。主要是 FP64 除法（每格每阶段约 8 次）；为了逐位相等不能换成乘倒数。
    1 个物种每格耗时是 10 个物种的约 1.8 倍，可能与测试初值里大量次正规数走除法慢路径有关，留到 C11 用真实密度分布再测。

- **C4（2026-12-02）。**
  - 扩散 kernel 的算术不变。`DeviceDiffusion` 改用表里的 `active`（不再从系数推断）。
  - z 方向分块按 nz 自动选行数：`diffusion_tile_lines(nz)` 取 32、16、8 行中 tile 不超过 48 KB 的最大者，都放不下（nz > 约 760）才用不分块的 kernel。
    codex 网格 nz = 200（行宽 205 个 double）选 16 行（26 KB）；原来固定 32 行要 52 KB，会退回到不分块的慢 kernel。
    `DeviceDiffusion::set_tile_lines` / `launch_diffusion_vertical(..., tile_lines)` 可强制 32/16/8/不分块，供测试和计时；
    强制的 tile 超过 48 KB 时自动申请更大的共享内存（设备不允许则抛异常）。
  - `test_cuda.cu` 加回扩散测试，并加了与 codex `main.cpp` 相同方式构造的 model.cfg 网格（`codex_grid()`：snap 几何网格，
    R、z 都到 100 kpc，140 × 200 格；60 个 bin，10 GV–10 PV；D0 = 3.017e28 cm²/s、δ = 1/3、vA = 30 km/s）。
    C3 的源注入测试也改用这个网格。比较函数 `compare_steps` / `compare_network_steps` 默认要求逐位相等（含 ghost）。
  - 结果（全部 0 个格点逐位不同，ghost 也相同）：
    - 小网格：D(Rg) 3 个物种 20 步、均匀 D 2 个物种 20 步、32/16/8/不分块各 5 步；D = 0 时不动状态；拒绝刚度 bin 数不同的状态和不支持的 tile 大小。
    - codex 网格：dt = 160 yr 网络模式 10 个物种 20 步；dt = 1e4 yr 质子 20 步；dt = 160 yr 时强制 32/8/不分块各 5 步。
  - A2000 上 codex 网格每步扩散耗时（ms）：

    | 物种数 | 自动（16 行） | 32 行（申请 52 KB） | 16 行 | 8 行 | 不分块 |
    |---|---|---|---|---|---|
    | 1 | 1.50 | 1.94 | 1.50 | 1.74 | 3.00 |
    | 10 | 12.2 | 15.0 | 12.2 | 13.6 | 63.7 |

    16 行比原来会落到的不分块 kernel 快 2–5 倍；申请超过 48 KB 的 32 行反而慢（每个 SM 只能放一个 block）。

- **C3（2026-12-02）。**
  - `source_kernel` 在 profile 为 0（+0.0 或 -0.0）时直接返回，与 codex `main.cpp` 只遍历 `profile != 0.0` 格点的循环一致；
    其余算术不变（主机先算 `dt*source_rate*w[s]`，设备 `__dadd_rn(q, __dmul_rn(factor, profile))`）。
  - `test_cuda.cu` 开始按步重建：保留第 2 步的设备查询、错误处理、`DeviceBuffer`/`DeviceState` 往返和 FP64 检查
    （表的上传改由 `test_cuda_tables.cu` 负责），加 C3 的源注入测试；第 4–9 步的旧测试暂时去掉，
    在 C4–C9 以 `claude/pde` 上的版本为模板逐个改写加回。Makefile 新增 `CUDA_PORTED_SOURCES/HEADERS`，
    `test_cuda` 只链接已移植的 kernel（目前只有 `kernels_source.cu`），`make cuda`/`make test-cuda` 构建并运行两个测试。
  - 源注入测试：初始密度在物理格点里有 +0.0、-0.0 和普通值（ghost 也填了值），CPU 参考照抄 codex 的稀疏列表循环，1 步和 20 步后比较：
    - 小网格 thin_disk（972 格里 315 个非零）和 gaussian（全部非零）；codex 尺寸网格（140 × 200 × 60）上 snr（带 1e5 GV 截断，10 个物种）、
      pulsar、thin_disk。
    - 所有情况 GPU 与 CPU 逐位相同、ghost 不变。对照：若按旧的稠密方式注入，有零格点的情况下会有 657 到 533 万个格点逐位不同
      （-0.0 变成 +0.0）；全非零的 gaussian 两种方式相同。测试把这两点都作为检查项。

- **C2（2026-12-02）。**
  - `cuda/device_tables.cuh` 按 C1 的表重写，每个 `Device*Tables` 多一个 `download()`，从设备数组重建主机端 `Tables`：
    - `DiffusionView` 加 `active`；其余不变。
    - `AdvectionView` 去掉倒数（`inverse_*`）和 `radial_active/vertical_active`，改成 `left_spacing/right_spacing/offset`、
      `radial_volume`、`vertical_width`。`dl+dr` 由 kernel 自己相加（与 CPU 同一次加法，逐位相同）。
    - `MomentumView` 换成 codex 的 remap + CN：`shifts`、`widths`、`left/right/multiplier/upper/inverse_pivot`、两端边界、`has_diffusion`、`dt`。
    - `NuclearView` 加 `decay_rate` 和每条转移的 `decay` 标志。
    - 新增 `PpView`/`DevicePpTables`：`continuous`、`gas`、`log_width`（离散模型为空）、`removal`、`loss`、CSR `offsets/parent/coefficient`。
  - 新测试 `test_cuda_tables.cu`（Makefile 目标 `test_cuda_tables`，`make cuda`/`make test-cuda` 现在只构建和运行它）：
    在小的非均匀网格和 codex 尺寸网格（140 × 200、60 个 bin）上，为 5 个算子的 13 种配置
    （扩散 3 种、对流 PLM/常数 2 种、动量有/无 Dpp、核反应全网络和子集、pp 连续/离散）上传表，
    再分别经 `download()` 和经 `view()` 里的裸指针读回，用 memcmp 比较。440 个数组和所有标量逐位相同。
    view 是 POD（`static_assert` 检查可平凡复制）。A2000 上 nvcc 13.4 + MSVC 编译无警告。
  - 旧 kernel（advection、momentum、nuclear）和 `gpu_evolver`、`test_cuda.cu`、`main_cuda.cpp` 还用旧的 view 字段，
    暂时编译不过；它们在 C3–C9 各自那一步改到新表上，再加回 `cuda` 目标。扩散 kernel 不用改，C4 时连同 `test_cuda` 的扩散部分一起重新编译测试。

- **C1（2026-12-02）。**
  - 五个求解器各加一个 `Tables` 结构和 `tables() const`，只读、只复制，不改任何已有成员或计算：
    - diffusion：与 claude 版相同的 ADI 系数，另加 `active`（等于 `advance()` 直接返回的条件取反）。
    - advection：每个方向、每个迎风侧（`positive` = 速度 ≥ 0，上游格 f-1；`negative` = 格 f），按面存 `left_spacing = xc-xl`、
      `right_spacing = xr-xc`、`offset = xf-xc`，用与 `face_value()` 相同的调用和减法算出，所以是同一批 double；
      另有 `radial_face`、`radial_volume = R_center*R_width`、`vertical_width` 和带 ghost 的速度。GPU 要照 codex 的写法做除法
      （`(c-l)/dl`、`(r-l)/(dl+dr)`、`/radial_volume`、`/vertical_width`），不能换成乘倒数。
    - momentum：`shifts[i*nz+j]`、`widths`、CN 系统的 `left/right/multiplier/upper/inverse_pivot`、`has_diffusion` 和两端边界类型。
    - nuclear：`order`、`destruction`、`decay_rate`、物理格的 `gas`，以及按（子核、子 bin）分组的 CSR 转移表
      （`parent`、`parent_bin`、`rate`、`decay` 标志），组内保持 `transfers_[d]` 的原始顺序，所以求和顺序与 CPU 相同。
    - pp：`continuous` 标志、`gas`、`log_width`、`removal`、`loss`，以及按子 bin 的 CSR（`parent`、`coefficient`）。
  - `test_tables.cpp` 重写，并加进 Makefile 的 `TESTS` 和 `test`。它只用表重建每个算子，按存储位（含 ghost）逐个比较，结果全部逐位相等：
    - diffusion：刚度相关、均匀和 D = 0 三种。
    - advection：36 种格式/风场组合。
    - momentum：两种出流边界、零通量、无 Dpp（纯重映射）、多 bin 位移（|shift| > 1）四种情况。
    - nuclear：全网络和换序子集，各跑碰撞为主（dt = 1e-6）和衰变明显（dt = 1e5）两种，气体含零格。
    - pp：连续和离散（临时生成的核表），气体含零格。
    - pp 连续在 CPU 上逐位相等，因为参考实现调用同一个 `std::log/expm1`；GPU 上仍按计划以 ≤ 1e-12 判定。
  - 加 `tables()` 后用 MSVC 重新编译（无警告），8 个 CPU 测试全部通过。用新 `cr_solver` 重跑 C0 的 5 个参考配置，
    33 个 `.bin` 输出与 C0 参考逐字节相同。

- **C0（2026-12-02）。**
  - 分支 `claude/pde-codex` 从 `caaaa00` 新建（无上游），放在 git worktree `CR_transport/cuda/CR_advection_codex`；
    `claude/pde` 仍在 `CR_transport/cuda/CR_advection_claude`，互不影响。
  - 从 `claude/pde`（`a86f2d1`）搬入：`cuda/` 全部文件、`test_cuda.cu`、`main_cuda.cpp`、`compare.py`、`CUDA_PORT.md`、
    `test_tables.cpp`（C1 改写的模板，C0 时不在 `TESTS` 里）。Makefile 加回 `cuda`/`test-cuda`/`cr_solver_cuda`/`test_cuda` 目标，
    `SOURCES` 用 codex 的（含 `pp_solver.cpp`）。这些 CUDA 目标要到 C2 才能重新编译通过：codex 的求解器还没有 `tables()`。
  - caaaa007 文件夹与 `caaaa00` 的源码完全相同；唯一的本地改动是 `model.cfg`：`dt_yr = 40`、`wind_profile = radial_saturating`
    （提交里是 160 和 `z_constant`）。分支上保留提交里的 `model.cfg`，参考运行用文件夹里的设置。
  - 本机 MSVC 14.44 编译 codex 的 `cr_solver` 和 7 个 CPU 测试，无警告；7 个测试（field、spatial、momentum、
    diffusion_model、nuclear、gas、pp）全部通过。
  - 参考运行（未改动的 codex `cr_solver`，供 C1 证明加 `tables()` 不改变结果）：网格 140 × 200、60 个刚度 bin、dt = 40 yr：
    质子 1000 步（advection 尾步 40 步、momentum 和 pp 尾步 100 步）；网络 200 步；质子 + pp 连续；质子 + pp 离散（Pythia 10 PV 表）；
    网络 + McMillan 气体 + CGM + local bubble + `z_linear` 风 + `snr` 源。输出都有限、无负值。
    输出和配置在会话临时目录 `scratchpad/codex_ref`，未改动的 CPU 程序在 `scratchpad/build_codex`；临时目录被清理时可从 `caaaa00` 重新生成。
  - CPU 单线程（MSVC `/O2`）耗时：质子约 26 ms/步，网络约 900 ms/步。按 dt = 40 yr 跑 1e7 yr（25 万步），网络模式单线程约 62 小时。

## 风险与注意事项

- **codex/pde 还在变。** 计划固定在 `caaaa00`；之后 codex 再有提交，需要重新比对它的 CPU 算子改了什么。
- **加 `tables()` 不能改变 CPU 结果。** C1 要用加接口前后的 `cr_solver` 输出做逐位比较来证明。
- **动量 remap 的分支多**（clamp、跨多个 bin、边界外流丢弃、clamp 到边界 bin 的沉积），测试要覆盖每个分支。
- **signed zero（±0）。** 源注入和“不跳过零速度方向”都会影响 ±0，测试用 memcmp 比较，所以要严格照 codex 的做法。
- **网格变成非均匀的几何网格**，nz 约 200，z 方向分块的共享内存要重新算（见扩散一行）。
- **pp 连续模型**是唯一不能逐位相等的地方；如果端到端差异超过 1e-11，再考虑在 GPU 上实现正确舍入的 log。
- 这些改动都只在本机 A2000（CUDA 13.4 + MSVC）上验证；集群上的 GCC 11.5 + CUDA 12.6 构建要到 C12 才检查。
