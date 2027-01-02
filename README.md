# Lura.jl

**Lura.jl** 是 **ESML v3.0.1**（能源系统建模语言，官方命名空间 `xmlns="https://www.ai4energy.cn/esml/v3"`）的原生 Julia 建模包。它基于纯正 Julia **多重分发（Multiple Dispatch）**架构提供声明式方程建模、动态仿真、数值优化与标准组件库联调能力，**零外部第三方 Julia 依赖**（仅使用标准库 `Base64`、`Downloads`、`Libdl`、`Printf`、`SHA`，`Test.detect_ambiguities(Lura, Base, LinearAlgebra) == 0` 零方法歧义），本地对接纯 Rust 物理与数值求解社区运行库（带版本-日期标签，如 `libesml-3.0.1-20270102-linux-x86_64.so`，通过 `install_runtime()` 一键获取），并支持通过 `RemoteBackend` / `remote=true`（严格唯一环境变量 `ESML_SERVER_URL` 与标准 `/v1/jobs` 协议）一键切换到远端无规模限制 ESML 集群。

---

## 核心特性

- **零外部依赖、开箱即用**：无需安装任何第三方 Julia 包或外部求解器，配套版本-日期标签社区运行库（`libesml-3.0.1-20270102-linux-x86_64.so` / `esml-3.0.1-20270102-windows-x86_64.dll`，社区版上限 ≤ 256 变量/方程、≤ 32 优化决策变量，下载与本地求解均启用 SHA-256 强制校验），毫秒级完成稳态、动态 ODE/DAE 与非线性优化求解。
- **100% 卫生宏与纯正 Julia 生态兼容**：提供 `@parameters`、`@variables`、`@variable`、`@equations`、`@constraint`（支持匿名、具名与双边链式约束）、`@objective` 与微分算子 `D(x)`，原生支持函数/循环局部作用域、Unicode 工程符号（`α`, `η`, `ρ`, `ΔT`）、1D/2D 向量矩阵变量 `P[1:n]`/`G[1:2,1:2]`、广播方程与 `inv`/`abs2`/`dot`/`c' * P`/`A * x`/`sum(xs)` 代数原语，同时保留 `Param` / `ParamArray` / `Var` / `VarArray` / `Equation!` / `Objective!` 函数式接口。
- **强物理量纲与全链路防错**：内置自动单位推导、别名规范化（如 `"°C" -> "degC"`）、跨物理量乘除自动合成（如 `kg/s × kJ/kg -> MW` 零手工系数）、带物理单位优化目标（`min p [MPa]`）与仿射换算（绝压 `MPa`/`kPa`/`Pa`/`bar`、表压 `kPag`/`Pag`、仿射温标 `degC`/`K`/`deltaK`、比焓 `kJ/kg`/`J/kg`、时间 `s`/`min`/`h` 等），编译期拦截跨量纲误加（`ESML-U001`）、仿射温标非法运算（`ESML-U002`）及未知/拼错单位（`ESML-U005`），并提供 SI 一致性残差表 `residuals(m)`。
- **6 种参考工质热物性（直算 + 双路符号反算 + 全工质护栏）**：`props` 同时支持纯数值查询（兼容字符串与 `Symbol`，涵盖 `rho`/`h`/`s`/`cp`/`cv`/`a`/`mu`/`k` 等物性）与符号方程嵌入反算（单相跨单位 `(h [kJ/kg], p [MPa]) -> T [degC]`、两相 `(T, h) -> x`），覆盖 `water`、`air`、`co2`、`r134a`、`nh3`（`ammonia`）、`ch4`（`methane`）并对全部 6 种工质启用三相点/临界点中文 `DomainError` 护栏与 `check(m)` 初值预警。
- **缩减空间精确优化与活跃状态边界**：采用二部图最大匹配缩减空间求解等式约束，并对被消元状态变量的上下界自动转化为有效边界约束，在常规内点、上限饱和与低谷下限激活工况下均严格满足 KKT 条件。
- **显式多任务与 XML 无损双向回环**：提供 `LuraTask`（`SteadyTask` / `SimulateTask` / `OptimizeTask`，严格不遮蔽 `Base.Task`）、`add_task!` / `run_task!` / `solve!(m; task=...)`（原生支持中文与连字符任务名）与内存/磁盘双路径 `to_xml` / `load_xml` / `load_esml` / `run_esml`，全面支持稳态、多任务动态 ODE（精确保留各任务 `tspan`）、带单位及有界优化模型无损回环，严格遵循 `xmlns="https://www.ai4energy.cn/esml/v3"`。
- **三模富展示与零重建在线扫描**：直接更新参数值（如 `P_load.val = 16.0`）并连续调用 `solve!(m)`，毫秒级完成多工况/日内多时段滚动优化；搭配 `check(m)` 求解前体检、`residuals(m)` 精确残差表，以及面向终端 REPL、Jupyter/Pluto `MIME"text/html"` 与 `MIME"text/latex"` 的三模富文本展示。

---

## 多重分发设计理念

`Lura.jl` 围绕 Julia 的**抽象类型层次（`AbstractLuraNode <: Number`）与多重分发**设计完整建模管线，绝非其他语言接口的机械翻译：

```text
AbstractLuraNode <: Number（零方法歧义表达式 AST 抽象树）
├── LuraConst        # 常数节点（自动兼容 Int / Float32 / Rational / Irrational π, ℯ）
├── LuraParam        # 物理参数（名称、数值、工程单位）
├── LuraVar          # 状态/决策变量（初值、上下界、工程单位、动态轨迹 trajectory）
├── LuraUnary        # 一元算子（-, +, sin, cos, exp, log, sqrt, abs, D）
├── LuraBinary       # 二元算子（+, -, *, /, ^, min, max）
└── LuraPropsCall    # 符号热物性反算节点（props.tp_* / props.tx_*）

AbstractBackend（求解后端多重分发，零代码改动切换执行端）
├── LocalBackend()                       -> 本地内置 C-ABI 社区运行库（libesml-3.0.1-20270102-*）
└── RemoteBackend(url; api_key, timeout) -> 远端 ESML 集群（ESML_SERVER_URL + /v1/jobs）

Lura.Library 多态扩展（与 Lura.Model 共享同一顶层泛型动词）
├── Lura.Library.search / load / fetch / verify_runtime_sha256
├── check(::LibraryComponent) / run(::LibraryComponent; backend=:auto|:local|:remote)
└── to_esml(::LibraryComponent) / to_xml(::LibraryComponent) / to_esmlx(::LibraryComponent)

props(...) 多重分发
├── props(prop, fluid; T::Real, p::Real)              -> Float64 本地内存直算
└── props(prop, fluid; T::AbstractLuraNode, p=...)    -> LuraPropsCall 方程内符号反算

value(...) 与 Base.show 三模多重分发
├── value(v::LuraVar) / value(P::AbstractArray)       -> 标量 Float64 或向量 Array{Float64} 读取
├── show(io, x)                                       -> 终端纯文本中文结构表与状态徽章
├── show(io, ::MIME"text/html", x)                    -> Jupyter / Pluto 富文本卡片
└── show(io, ::MIME"text/latex", x)                   -> 论文/Notebook 原生 LaTeX 公式渲染
```

---

## 安装、环境要求与快速校验

- **Julia 版本要求**：`Julia >= 1.9`（`Project.toml` `[compat]` 声明 `julia = "1.9"`，已在 **Julia 1.11.5 / 1.13.1** 全量实测通过）。
- **标准安装与运行库获取**（文件名带“版本-日期”标签：Linux 为 `libesml-3.0.1-20270102-linux-x86_64.so`，Windows 为 `esml-3.0.1-20270102-windows-x86_64.dll`）：

```julia
using Pkg
Pkg.add(url="https://github.com/ai4energy/Lura.jl")
using Lura
Lura.install_runtime()   # 从 https://www.ai4energy.cn/esml/v3/runtime/ 下载（GitHub Release 为备用源）
```

### 国内 / 网络受限环境替代安装方案

`Lura.jl` **零第三方 Julia 包依赖**（仅使用标准库），运行本身并不需要注册表；但首次调用 `Pkg.add(url=...)` 时，Julia `Pkg` 可能自动尝试从 GitHub 克隆 `JuliaRegistries/General.git`，在网络受限环境下易出现长时间卡顿或超时。可任选以下方案解决：

1. **本地克隆后直接启用项目或 `Pkg.develop`（完全绕过 `General` 注册表克隆，推荐）**

   ```bash
   git clone https://github.com/ai4energy/Lura.jl.git
   # 方式 A：直接以克隆目录为项目环境启动，零注册表访问
   julia --project=Lura.jl -e 'using Lura; Lura.install_runtime()'
   ```

   若需在其他 Julia 工程中复用，可通过本地路径以开发模式挂接（不触发远端注册表克隆）：

   ```julia
   using Pkg
   Pkg.develop(path="/path/to/Lura.jl")   # Windows 示例：Pkg.develop(path=raw"C:\path\to\Lura.jl")
   using Lura
   Lura.install_runtime()
   ```

2. **配置 `JULIA_PKG_SERVER` 国内镜像源后再执行 `Pkg.add`**

   将包服务器切换为国内高校镜像（如北外 BFSU、清华 TUNA 或中科大 USTC），加速注册表拉取：

   ```bash
   # Linux / macOS
   export JULIA_PKG_SERVER="https://mirrors.bfsu.edu.cn/julia"
   # 亦可选 https://mirrors.tuna.tsinghua.edu.cn/julia 或 https://mirrors.ustc.edu.cn/julia
   julia -e 'using Pkg; Pkg.add(url="https://github.com/ai4energy/Lura.jl")'
   ```

   ```powershell
   # Windows PowerShell
   $env:JULIA_PKG_SERVER = "https://mirrors.bfsu.edu.cn/julia"
   julia -e 'using Pkg; Pkg.add(url="https://github.com/ai4energy/Lura.jl")'
   ```

   如需长期生效，可将 `ENV["JULIA_PKG_SERVER"] = "https://mirrors.bfsu.edu.cn/julia"` 写入 `~/.julia/config/startup.jl`。

3. **离线复用 `~/.cache/esml/` 已下载运行库**

   `Lura.jl` 与 `pylura`、`Lura.m` 等 Ai4Energy 语言库共享同一默认运行库缓存目录 `~/.cache/esml/`（Windows 为 `%USERPROFILE%\.cache\esml\`）：
   - 若本机已通过其他 Ai4Energy 库安装过对应平台运行库，或已手动将 `libesml-3.0.1-20270102-linux-x86_64.so` / `esml-3.0.1-20270102-windows-x86_64.dll` 拷入 `~/.cache/esml/`，执行 `Lura.install_runtime()` 时仅做本地 **SHA-256 校验**并**直接复用**，不发起网络请求；直接 `using Lura` 求解也会自动发现该缓存文件。
   - 若运行库存放在其他目录或路径，可在离线环境中显式指定环境变量（缓存损坏时可调用 `Lura.install_runtime(force=true)` 重新获取）：

   ```julia
   ENV["ESML_CACHE_DIR"]  = "/path/to/esml-cache"                          # 自定义缓存目录
   ENV["ESML_PUBLIC_LIB"] = "/path/to/libesml-3.0.1-20270102-linux-x86_64.so"  # 或直接指向动态库文件
   ```

### 快速校验本地内核版本

若采用方案 1 本地克隆项目环境，请在命令中加上 `--project=Lura.jl`：

```bash
julia -e 'using Lura; println("ESML 内核版本：", engine_version(), " | C-ABI ", abi_version())'
```

---

## 快速上手一览表

| 建模环节 | 宏声明式写法（推荐） | 函数式写法 | 核心说明 |
| :--- | :--- | :--- | :--- |
| 创建模型 | `m = Model("Heater")` | `Model("Grid"; backend=RemoteBackend())` | 默认 `LocalBackend()`；`remote=true` 切换远端集群 |
| 声明参数 | `@parameters m begin T_in = 25.0, unit = "degC" end` | `Param(m, 25.0; name="T_in", unit="degC")` | 支持标量、向量 `a[1:3]`、`ParamArray` 与工程单位 |
| 声明变量 | `@variables m begin P_min <= P[1:3] <= P_max, start = P0 end` | `Var(m, 2.0; name="P", lb=0.0, ub=10.0, unit="MW")` | 亦支持 `@variable`、`VarArray`、2D 矩阵与 Unicode |
| 声明方程/约束 | `@equations m begin sum(P) ~ P_load end` | `Equation!(m, sum(P) ~ P_load)` | 宏内兼容 `~`/`==`/`<=`/`>=`/`.~`/`.==` 与具名 `@constraint` |
| 时间导数 | `D(T) ~ -(T - T_amb) / tau` | `Equation!(m, D(T) ~ -(T - T_amb) / tau)` | 自动识别动态 ODE/DAE 并回填 `sol.times` / `T.trajectory` |
| 优化目标 | `@objective m Min sum(a[i]*P[i]^2 for i in 1:3)` | `Objective!(m, expr; sense=:min)` | 支持 `Min`/`Max`、带单位目标与缩减空间活跃边界 |
| 模型体检 | `rep = check(m)` | `residuals(m)` | 求解前自由度/物性域/内核预检 + 求解后 SI 一致性残差表 |
| 执行求解 | `sol = solve!(m; disp=true)` | `solve!(LocalBackend(), m; tspan=(0.0, 3600.0))` | 按后端多重分发求解并写回变量（`value(x)`、`value(P)`、`sol[x]`） |
| 参数扫描 | `P_load.val = 16.0; solve!(m)` | — | 零重建复用单模型完成多时段/多工况连续求解（自动拦截 `NaN`/`Inf`） |
| 多任务调度 | `add_task!(m, SimulateTask("cool_30s"; tspan=(0, 30)))` | `run_task!(m, "cool_30s")` / `solve!(m; task=...)` | 支持 `SteadyTask`/`SimulateTask`/`OptimizeTask` 与中文/连字符名 |
| 热物性计算 | `props("h", "water"; T=373.15, p=101325.0)` | `props("h", "water"; T=T_var, p=p_mpa) ~ h_kj` | 6 种工质直算、全工质三相点护栏与单相/两相跨单位符号反算 |
| 双向标准导出 | `xml = to_xml(m); m2 = load_xml(xml)` | `to_esml(m)` / `load_xml("model.xml")` / `run_esml(...)` | 支持字符串与磁盘路径，多任务 ODE/单位/优化无损回环 |

---

## 30 秒上手示例

```julia
using Lura

m = Model("HeaterBalance"; backend=LocalBackend())

@parameters m begin
    T_in = 25.0, unit = "degC"
    ΔT   = 35.0, unit = "deltaK"
end
@variables m begin
    T_out = 300.0, unit = "K"
end
@equations m begin
    T_out ~ T_in + ΔT
end

@assert check(m).ok
sol = solve!(m; disp=true)
println("出口温度 T_out = ", value(T_out), " K")   # => 333.15 K
println("最大残差 = ", residuals(m).max_abs_residual)

show(m)                                            # 终端结构表 / Jupyter & Pluto 自动渲染 HTML 或 LaTeX
xml = to_xml(m)                                    # 导出标准 ESML v3.0 XML (xmlns="https://www.ai4energy.cn/esml/v3")
m2  = load_xml(xml)                                # 无损反向加载为 Lura.Model
```

---

## 六大行业 8 份顶配实跑算例与多重分发进阶教程

`examples/` 目录提供覆盖**热工换热、建筑暖通、油气化工、电力微电网、生物制药与水处理**六大行业的 8 份纯中文、独立可运行算例，每份均包含解析解 / 物理守恒 / 有界 KKT / 标准库交叉校验，均已通过 `julia --project=.` 零报错实跑验证。系统化的多重分发工程范式、弱依赖 `LinearAlgebra` 扩展与标准库双后端路由指南请参阅 **[多重分发进阶教程](examples/MULTIPLE_DISPATCH_TUTORIAL.md)**：

| 序号 | 算例脚本 | 所属行业与物理场景 | 核心验证能力 |
| :---: | :--- | :--- | :--- |
| 01 | [examples/01_steady_heat_balance.jl](examples/01_steady_heat_balance.jl) | **热工换热**：逆流管壳式换热器稳态热平衡、LMTD 面积反算与结垢灵敏度 | Unicode 符号（`ΔT1`/`ΔT2`/`ΔT_lm`）、含 `log` 6 方程稳态求解、ε-NTU 双重校核、零重建结垢复算、`check(m)` / `residuals(m)`、REPL + HTML + LaTeX 三模展示与 `to_xml` 7 类结构节点校验 |
| 02 | [examples/02_units_and_dimensions.jl](examples/02_units_and_dimensions.jl) | **热工换热**：蒸汽母管绝压/表压减压、供暖温升、汽轮机量纲合成与带单位优化 | 全原生 `MPa`/`kPa`/`kPag`/`bar`/`degC`(`°C`)/`deltaK`/`kJ/kg`/`MW` 换算、`kg/s × kJ/kg -> MW` 自动合成、带单位变量上下界与直接最小化 `min p [MPa]`、SI 残差表与 `ESML-U001`/`U002`/`U005` 三重防错 |
| 03 | [examples/03_dynamic_ode_tank.jl](examples/03_dynamic_ode_tank.jl) | **建筑暖通**：工业集中供热单箱与双级串联蓄热水箱热惯性降温 ODE | `check(m)` 预检、`D(T) ~ -(T - T_amb) / tau` 5 时刻终值与 201 点全轨迹散热剖面、能量守恒闭环、末步导数残差、LaTeX 微分方程渲染及双级串联向量 ODE `T_stg[1:2]` 二阶解析校核 |
| 04 | [examples/04_fluid_props_and_pr_eos.jl](examples/04_fluid_props_and_pr_eos.jl) | **油气化工**：6 种工质热物性、双路符号反算与超临界 $\mathrm{CO_2}$/高压 $\mathrm{CH_4}$ PR 方程 | 6 工质全物性（含绝热指数 $\gamma$ 与声速 $a$）、两相 `h_fg = T·s_fg`、全工质三相点/超临界护栏（含 `co2`/`air` 极低温拦截零内部路径泄露）与 `check(m)` 预警、跨单位 `tp`/`tx` 符号反算、PR 方程通用对比 |
| 05 | [examples/05_park_economic_dispatch.jl](examples/05_park_economic_dispatch.jl) | **电力微电网**：工业园区 3 机组微电网非线性经济调度与低碳约束优化 | `check(m)` + 向量变量 `P[1:3]` + `value(P)` + `sum(P) ~ P_load` + `@constraint` 具名低碳约束 + `@objective Min`，覆盖 12 MW 内点、16 MW 高峰、17.5 MW 上限饱和、**3.0 MW 低谷下限激活** KKT 校核、日内 8 时段零重建滚动扫描与低碳优化 |
| 06 | [examples/06_esml_xml_and_remote.jl](examples/06_esml_xml_and_remote.jl) | **暖通蓄热与集群**：蓄热站/冷机多任务编排、全类型 XML 双向回环与远端集群接入 | 显式 `SimulateTask`/`OptimizeTask`/`run_esml` 与中文/连字符任务名、**多任务动态 ODE（保留 `tspan`）+ 磁盘/带单位/有界优化全类型 `load_xml` 无损回环**、`LocalBackend` vs `RemoteBackend` 切换与 `/v1/jobs` 全状态机及错误防吞核验 |
| 07 | [examples/07_biopharma_sip_and_library.jl](examples/07_biopharma_sip_and_library.jl) | **生物制药**：1000 L 在位纯蒸汽灭菌罐（SIP & $F_0$）与 2000 L 补料分批发酵优化 + `11-biopharma` 标准库联调 | `AbstractBiopharmaUnit` 设备族多重分发、IAPWS-IF97 饱和蒸汽物性、35 min/20 min 双任务与冷口袋故障零重建推演、能量守恒闭环、`LuraAxisArray` + `LinearAlgebra.dot` 四阶段补料优化、`11-biopharma` 标准库交叉校核与 280 变量双后端路由 |
| 08 | [examples/08_water_treatment_ro_and_library.jl](examples/08_water_treatment_ro_and_library.jl) | **水处理与膜分离**：海水反渗透（RO）脱盐压力优化与 IWA ASM1 好氧曝气池 + `08-water-treatment` 标准库联调 | `AbstractWaterUnit` 设备族多重分发、ASTM D4516 水温谱扫描（5~35 °C）与 RO 压力量纲无量纲化闭合、第二定律效率校核、2 h ASM1 曝气与三廊道 `LuraAxisArray` 鼓风优化、`08-water-treatment` 标准库跨模型精度校核与 `.esmlx` 安全护栏 |

一键逐份实跑全部 8 份六大行业算例：

```bash
for f in examples/0[1-8]_*.jl; do
    julia --project=. "$f"
done
```

若已下载或本地挂载 Ai4Energy 标准组件库（`Lura.Library.fetch("3.0.1")` 或设置 `ESML_LIBRARY_PATH`），示例 07 与 08 将自动启用全量 `11-biopharma` / `08-water-treatment` 社区库联调与跨模型数值交叉校核。

---

## 内置物理单位与 6 种参考工质速查

### 常用标准物理单位

| 物理量类别 | 支持的标准单位（常用别名自动规范化） | 说明与典型场景 |
| :--- | :--- | :--- |
| 压力 | `Pa`、`kPa`、`MPa`、`bar`、`Pag`、`kPag` | `Pag`/`kPag` 为仿射表压，自动叠加 101.325 kPa 标准大气压 |
| 温度与温差 | `K`、`degC`（别名 `°C`/`℃`）、`deltaK` | `degC` 仅允许求温差或加 `deltaK`，禁止 `degC + degC` 与标量倍乘 |
| 比焓 / 功率 / 能量 | `J/kg`、`kJ/kg`、`MJ/kg`；`W`、`kW`、`MW`、`GW`；`J`、`kJ`、`MJ`、`kWh`、`MWh` | 支持 `kg/s × kJ/kg -> MW` 等跨物理量自动合成，支持带单位优化目标 |
| 质量与流量 / 时间 | `kg`、`g`、`kg/s`；`s`、`ms`、`min`、`h`、`d` | 与微分算子 `D(x)` 协同保证动态方程时间量纲一致 |
| 几何与物性 / 电气 | `m`、`mm`、`m^3`（`m3`）、`kg/m^3`（`kg/m3`）、`m/s`；`A`、`kA`、`V`、`kV` | 可与 `CUR/kWh`、`CUR/MWh`、`CUR/h` 能源经济单位组合使用；未知/拼错单位拦截为 `ESML-U005` |

### 6 种内置参考工质（零外部物性库依赖）

| 规范名称 | 常用别名 | 典型应用领域 | 三相点温度 | 临界温度 | 最高有效温压 |
| :--- | :--- | :--- | :---: | :---: | :---: |
| `water` | `h2o`、`steam`、`r718` | 锅炉、汽轮机、集中供热与余热回收 | `273.16 K` | `647.10 K` | `2273 K / 100 MPa` |
| `air` | `r729` | 燃气轮机压气机、空分与暖通空调 | `59.75 K` | `132.53 K` | `2000 K / 100 MPa` |
| `co2` | `r744`、`carbondioxide` | 超临界 $\mathrm{CO_2}$ 布雷顿循环、热泵与碳捕集封存 | `216.59 K` | `304.13 K` | `1100 K / 100 MPa` |
| `r134a` | — | 工业热泵、有机朗肯循环与冷水机组 | `169.85 K` | `374.21 K` | `600 K / 70 MPa` |
| `nh3` | `ammonia`、`r717` | 工业制冷、储氨与零碳燃料系统 | `195.50 K` | `405.56 K` | `700 K / 100 MPa` |
| `ch4` | `methane`、`r50` | 天然气输配管网、燃气轮机与冷热电联供 | `90.69 K` | `190.56 K` | `700 K / 100 MPa` |

> **工程提示**：在紧邻沸腾相界处（如常压水 `373.15 K, 101325 Pa`）查询输运物性 `mu`/`k` 时，建议偏离饱和线 `±0.1 K` 以上以明确指定液相或气相。本地社区运行库中，6 种工质均完整支持单相 `(T, p)` 查询与饱和线 `psat`/`tsat` 查询（有效低压下限 `p >= 1.0 Pa`）；两相干度 `(T, x)` 查询当前面向 `water` 提供 `h`/`s`/`rho`/`u`/`mu`/`k`/`psat`/`tsat`，其余工质的两相物性及扩展工质库可通过 `RemoteBackend` 访问远端旗舰内核。

---

## 本地内核与远端集群模式（`LocalBackend` vs `RemoteBackend`）

| 后端类型 | 启用方式 | 适用场景与规模 | 协议与唯一环境变量 |
| :--- | :--- | :--- | :--- |
| **`LocalBackend()`**（默认） | `Model("Demo")` 或 `remote=false` | 教学实验、算法原型、单设备与中小园区建模（上限 ≤ 256 变量/方程、≤ 32 优化决策变量） | 本地内存 C-ABI（`libesml-3.0.1-20270102-linux-x86_64.so` / `esml-3.0.1-20270102-windows-x86_64.dll`），零网络依赖 |
| **`RemoteBackend`** | `Model("Grid"; remote=true)` 或 `backend=RemoteBackend()` | 大规模综合能源系统、多时段耦合调度、高维非线性优化与集群并行计算 | 严格唯一环境变量 `ESML_SERVER_URL`，标准 3 步 `/v1/jobs` 异步协议 |

远端集群接入示例（建模方程无需改动一行）：

```julia
ENV["ESML_SERVER_URL"] = "https://your-esml-gateway.example.com"

# 方式一：通过 remote=true 自动读取 ENV["ESML_SERVER_URL"]
m = Model("LargeScalePark"; remote=true, timeout=120.0)
sol = solve!(m; disp=true)

# 方式二：显式构造 RemoteBackend，通过多重分发覆盖后端
rb = RemoteBackend("https://your-esml-gateway.example.com"; api_key="your-token", timeout=120.0)
sol2 = solve!(rb, m; disp=true)
```

---

## 常见物理与配置错误速查

| 错误标识 | 典型触发原因 | 排查与修正建议 |
| :--- | :--- | :--- |
| `ESML-U001` | 方程中混加不同物理量纲（如压力 `[Pa]` + 温度 `[K]`） | 检查变量/参数 `unit` 声明或补齐物理换算系数使两侧量纲一致 |
| `ESML-U002` | 对仿射温标（`degC`）执行非法相加（`T1 + T2`）或倍乘（`2 * T1`） | 仅对摄氏温度求温差（`T2 - T1`）或加温差（`degC + deltaK`），乘除请转至 `[K]` |
| `ESML-U005` | 使用了未注册或拼写错误的物理单位（如 `"Kelvins"` / `"Mpa"`） | 对照上方标准物理单位表修正大小写与符号写法 |
| `DomainError`（物性护栏） | 任意工质低于三相点（如水 `< 273.16 K`、$\mathrm{CO_2} < 216.59\text{ K}$）、超临界区传干度 `x` 或 `T <= 0`/`p <= 0` | 检查工质温度/压力/干度是否落在参考物性有效定义域内 |
| `ESML_SERVER_URL` 缺失 | 启用 `remote=true` 或 `RemoteBackend()` 且未设置 `ENV["ESML_SERVER_URL"]` | 设置 `ENV["ESML_SERVER_URL"] = "https://..."` 或显式传入 `host`/`url` |

---

## 运行测试套件

```bash
# 标准 Pkg 测试入口（全量单元测试）
julia --project=. -e 'using Pkg; Pkg.test()'

# 或直接运行测试脚本
julia --project=. test/runtests.jl
```

---

## 开源许可与维护

- **开源部分**：本仓库内 `Lura.jl` 语言前端源代码、示例与测试遵循 **Apache License 2.0** 协议（详见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)）。
- **社区求解运行库**：预编译本地求解运行库（如 `libesml-3.0.1-20270102-linux-x86_64.so` / `esml-3.0.1-20270102-windows-x86_64.dll`）遵循 Ai4Energy 专有免费社区运行库许可（详见 [RUNTIME_LICENSE.md](RUNTIME_LICENSE.md)，上限 ≤ 256 变量/方程、≤ 32 优化决策变量与 6 种基础工质），由 `Lura.install_runtime()` 从官方地址下载并校验 SHA-256。
- **官方标准**：严格遵循 **ESML v3.0.1** 开放能源建模标准：`https://www.ai4energy.cn/esml/v3`
- **维护团队**：Ai4Energy · 数智能源研究组（西安交通大学 绿色氢电全国重点实验室 / 新能源科学技术与工程学院）
