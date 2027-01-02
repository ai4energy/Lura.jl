# Lura.jl 六大行业建模体系与多重分发进阶教程

> **所属生态**：Ai4Energy · ESML v3.0.1（官方命名空间 `xmlns="https://www.ai4energy.cn/esml/v3"`）  
> **维护团队**：Ai4Energy · 数智能源研究组（西安交通大学 绿色氢电全国重点实验室 / 新能源科学技术与工程学院）

本教程面向已熟悉基础宏语法的工程与科研用户，系统阐述如何充分发挥 Julia 语言的核心优势——**抽象类型层次与多重分发（Multiple Dispatch）**，在零外部第三方依赖前提下构建高复用、强物理量纲自洽、可与 Ai4Energy 官方标准组件库（`esml-libraries`）无缝联调的跨行业机理模型。

---

## 一、六大行业顶配实跑示例全景图

`examples/` 目录已完整覆盖能源、化工、暖通、电力、生物制药与水处理六大核心流程工业，全部 8 份 `.jl` 算例均内置解析解、物理守恒闭环或有界 KKT 校核，并可直接用 `julia --project=.` 独立实跑：

| 行业领域 | 算例脚本 | 典型工程装备与物理机理 | 核心演示的 Lura.jl 与多重分发特性 |
| :--- | :--- | :--- | :--- |
| **1. 热工换热与余热回收** | [01_steady_heat_balance.jl](01_steady_heat_balance.jl)<br>[02_units_and_dimensions.jl](02_units_and_dimensions.jl) | 逆流管壳式换热器 LMTD 面积反算、蒸汽母管绝压/表压减压、汽轮机量纲合成 | Unicode 符号、`log` 节点分发、ε-NTU 校核、仿射温压（`degC`/`kPag`）、`ESML-U001`/`U002`/`U005` 编译期防错与带单位优化 |
| **2. 建筑暖通与集中供热** | [03_dynamic_ode_tank.jl](03_dynamic_ode_tank.jl)<br>[06_esml_xml_and_remote.jl](06_esml_xml_and_remote.jl) | 单箱与双级串联蓄热水箱热惯性降温、冷机负荷分配与多任务编排 | `D(x)` 动态 ODE、201 点全轨迹能量守恒闭环、`LuraTask`（`SimulateTask`/`OptimizeTask`）、XML 双向无损回环与 `RemoteBackend` |
| **3. 能源热力学与油气化工** | [04_fluid_props_and_pr_eos.jl](04_fluid_props_and_pr_eos.jl) | 6 种参考工质全物性、湿蒸汽干度反算、超临界 $\mathrm{CO_2}$ 与高压 $\mathrm{CH_4}$ PR 方程 | `props` 数值直算 vs 符号方程嵌入双路多重分发、全工质三相点与超临界 `DomainError` 护栏、无量纲化 PR 求解 |
| **4. 电力与综合能源微电网** | [05_park_economic_dispatch.jl](05_park_economic_dispatch.jl) | 工业园区 3 机组非线性经济调度、日内 8 时段滚动与低碳约束优化 | 向量变量 `P[1:3]`、`value(P)`、`@constraint` 具名耦合不等式、缩减空间上下界活跃 KKT 校核与零重建滚动扫描 |
| **5. 生物制药与无菌过程** | [07_biopharma_sip_and_library.jl](07_biopharma_sip_and_library.jl) | 1000 L 在位纯蒸汽灭菌罐（SIP & $F_0$ 致死率）、2000 L 补料分批发酵四阶段补料优化 | `AbstractBiopharmaUnit` 设备族多重分发、IAPWS-IF97 饱和蒸汽物性、`LuraAxisArray` + `LinearAlgebra.dot` + `11-biopharma` 标准库联调 |
| **6. 水处理与膜分离工程** | [08_water_treatment_ro_and_library.jl](08_water_treatment_ro_and_library.jl) | 海水反渗透（RO）脱盐与 PX 能量回收、IWA ASM1 好氧曝气池与三廊道鼓风优化 | `AbstractWaterUnit` 设备族多重分发、ASTM D4516 水温谱扫描、RO 压力量纲无量纲化闭合 + `08-water-treatment` 标准库跨模型校核 |

一键逐份运行全部六大行业 8 份算例：

```bash
# 离线独立运行全部 8 份算例
for f in examples/0[1-8]_*.jl; do
    julia --project=. "$f"
done

# 接入 Ai4Energy 标准组件库（esml-libraries）全量联调（含 11-biopharma 与 08-water-treatment 交叉校核）
ESML_LIBRARY_PATH=/path/to/esml-libraries julia --project=. examples/07_biopharma_sip_and_library.jl
ESML_LIBRARY_PATH=/path/to/esml-libraries julia --project=. examples/08_water_treatment_ro_and_library.jl
```

---

## 二、核心进阶技巧 1：`AbstractLuraNode <: Number` 与线性代数弱依赖扩展

`Lura.jl` 的表达式抽象树根类型 `AbstractLuraNode` 继承自 `Number`（而非 `Real`），与实数类型保持完全正交，在跨 `Lura`、`Base` 与 `LinearAlgebra` 全量检测下严格满足 **0 方法歧义**：

```julia
using Test, LinearAlgebra, Lura
@assert isempty(Test.detect_ambiguities(Lura, Base, LinearAlgebra))
```

加载标准库 `LinearAlgebra` 时，`LuraLinearAlgebraExt` 包扩展自动激活，无需任何额外包装即可直接书写纯正 Julia 向量与矩阵代数表达式：

```julia
using Lura, LinearAlgebra

m = Model("MatrixDispatch")
stages = [:lag, :exp_1, :exp_2, :prod]
dt_h   = [2.0, 3.0, 3.0, 4.0]
w_diag = Diagonal([1.0, 1.4, 2.0, 1.2])

@variables m 0.0 <= F[stages] <= 30.0, start = 10.0
F_vec = [F[s] for s in stages]

@expressions m begin
    V_added = dot(dt_h, F_vec)               # LinearAlgebra.dot 直接作用在 AbstractLuraNode 上
    J_quad  = F_vec' * w_diag * F_vec        # 二次型矩阵-向量乘积零常量折叠
end
```

---

## 三、核心进阶技巧 2：面向行业设备族的抽象类型层次设计

在工程流程建模中，推荐按物理域抽象出轻量级**规格结构（Spec Structs）**，再对统一泛型动词（`build_unit_model`、`audit_unit`、`evaluate_kpis`）实施多重分发，使工艺参数与建模方程彻底解耦。以生物制药与水处理为例（完整代码见示例 07 与示例 08）：

```julia
abstract type AbstractProcessUnit end

struct SipVesselSpec <: AbstractProcessUnit
    T_steam::Float64
    C_wall::Float64
    C_cold::Float64
    UA_steam::Float64
    UA_cold::Float64
end

struct RoDesalinationSpec <: AbstractProcessUnit
    Q_f::Float64
    C_f::Float64
    P_f_mpa::Float64
    T_op_C::Float64
end

# 同一泛型入口按设备类型自动分派至不同机理模型与合规审计逻辑
build_model(u::SipVesselSpec; backend::AbstractBackend=LocalBackend()) = ...
build_model(u::RoDesalinationSpec; backend::AbstractBackend=LocalBackend()) = ...

audit_unit(u::SipVesselSpec, bundle, sol::SolveResult) = ...       # 校核 F0 >= 15 min 与 P <= MAWP
audit_unit(u::RoDesalinationSpec, bundle, sol::SolveResult) = ...  # 校核水/盐守恒与第二定律效率
```

该范式的三大工程收益：
1. **开放扩展、零侵入**：新增离心机、层析柱或热泵单元时，仅需新增一个 `struct` 及其分派方法，无需改动既有流程调度器。
2. **后端无关**：`backend::AbstractBackend` 作为正交维度传入 `solve!(backend, m)`，同一设备族在本地社区运行库与远端 ESML 集群间一键切换。
3. **测试友好**：每个设备规格均可直接挂载解析解或标准库基线执行回归断言。

---

## 四、核心进阶技巧 3：`props(...)` 与 `value(...)` 的双路/递归多重分发

### 4.1 `props(...)`：直算与方程内符号反算合一

同一个 `props(prop, fluid; T=..., p=...|x=...)` 函数根据实参类型自动分派：

- **全实参为 `Real`**：经过 6 工质物理域护栏（三相点/临界点/正温压校验）后直接调用 C-ABI 返回 `Float64`，如灭菌纯蒸汽饱和压力与汽化潜热：
  ```julia
  P_sat = props("psat", "water"; T=397.15, x=1.0)
  h_fg  = props("h", "water"; T=397.15, x=1.0) - props("h", "water"; T=397.15, x=0.0)
  ```
- **任一实参为 `AbstractLuraNode`**：构造 `LuraPropsCall` AST 节点，直接嵌入 `@equations` 参与非线性联立求解与跨单位物性反算（支持 `tp` 反求 `T`/`p` 与 `tx` 反求饱和 `T`/`x`）。

### 4.2 `value(...)`：跨容器递归读取

`value` 对多种数据结构实施统一多重分发，后处理代码无需编写繁琐循环：

| 输入对象 | 返回类型与语义 |
| :--- | :--- |
| `value(v::LuraVar)` / `value(p::LuraParam)` | 标量 `Float64` 当前解或参数值 |
| `value(expr::AbstractLuraNode)` | 基于当前模型解直接求值 `@expressions` 中间物理量（不引入额外求解变量） |
| `value(P::AbstractArray{LuraVar})` | 同形状 `Array{Float64}`（向量/矩阵） |
| `value(F::LuraAxisArray)` | 保留符号轴键的 `LuraAxisArray{Float64}`（支持 `qv[:exp_2]`、`qv[:lane_B]`） |
| `value(D::Dict{K,LuraVar})` | 保留稀疏条件索引键的 `Dict{K,Float64}` |

---

## 五、核心进阶技巧 4：`Lura.Library` 标准库统一接口与双后端路由

`Lura.jl` 将顶层泛型函数 `check`、`Base.run`、`to_esml`、`to_xml` 与 `to_esmlx` 统一扩展到 `LibraryComponent`，使其与自建 `Lura.Model` 具备一致的工程体验：

```julia
using Lura

# 1. 本地求解前自动校验官方社区运行库 SHA-256（防运行库损坏或篡改 [LURA-LIB-004]）
#    Linux x86_64 运行库文件：libesml-3.0.1-20270102-linux-x86_64.so
#    官方 SHA-256：eb6ede4dd6d21df8b22d2b5949350545e5544bca2556f7b3bffb8f356749b3a3
Lura.Library.verify_runtime_sha256()

# 2. 按中文关键词、学科、域或分级检索标准组件（首次联网可执行 Lura.Library.fetch("3.0.1")）
hits = Lura.Library.search("反渗透"; discipline="water", tier="community")

# 3. 加载组件、预检并按 backend=:auto 自动路由（<=256 变量走本地内核，超规模或 .esmlx 走远端）
comp = Lura.Library.load("08-water-treatment/membranes/ro-membrane-desalination:RoMembraneModule")
@assert check(comp)["ok"]
res  = run(comp; task="ro_design_steady", backend=:auto)
xml  = to_xml(comp)   # 导出标准 ESML v3.0.1 XML (xmlns="https://www.ai4energy.cn/esml/v3")
```

### 双后端自动路由与规范错误码速查

| 场景 | `:local` | `:auto`（未设 `ESML_SERVER_URL`） | `:auto`（已设 `ESML_SERVER_URL`） | `:remote` |
| :--- | :---: | :---: | :---: | :---: |
| 开源社区组件（≤ 256 变量、≤ 32 决策变量、内置 6 工质） | 本地求解 | 本地求解 | 本地求解 | 远端 `/v1/jobs` |
| 超规模组件（> 256 变量或超决策上限/扩展工质） | 报错 `[LURA-LIB-002]` | 报错 `[LURA-LIB-002]` | **自动路由远端** | 远端 `/v1/jobs` |
| 商业加密组件（`.esmlx`） | 报错 `[LURA-LIB-003]` | 报错 `[LURA-LIB-003]` | **自动路由远端** | 远端 `/v1/jobs` |
| 运行库 SHA-256 不匹配 | 报错 `[LURA-LIB-004]` | 报错 `[LURA-LIB-004]` | 报错 `[LURA-LIB-004]` | 不依赖本地库 |

> **环境变量铁律**：`ESML_SERVER_URL` **仅用于远端求解服务**（标准 `/v1/jobs` 协议），不用于下载运行库或社区组件库；运行库与组件库分别由 `Lura.install_runtime()` 与 `Lura.Library.fetch("3.0.1")` 从官方发布地址拉取。

---

## 六、核心进阶技巧 5：工程数值尺度归一化与零重建扫描

在编写非线性机理方程（尤其是膜分离、生化动力学与高维优化）时，务必注意**方程残差量纲归一化**：

- **反面案例**：反渗透水通量方程若直接写 `J_w ~ A_w_eff * ndp_mpa`，两侧量级均为 $10^{-6}\text{ m/s}$，当绝对收敛容差为 $10^{-6}$ 时，即使净驱动压偏差 40% 也可能被误判收敛。
- **推荐写法**：改写为压力量纲闭合 `J_w / A_w_eff ~ ndp_mpa`（两侧均为 $O(1)\text{ MPa}$），使牛顿法在 5 °C 冷水至 35 °C 热水全温区稳定收敛至 $< 10^{-10}$ 相对误差，与 `08-water-treatment` 标准库 `RoMembraneModule` 吻合至 $10^{-5}$ 以内。
- **零重建在线扫描**：使用 `set_value!(param, val)`、`set_start!(var, val)` 与原子校验 `set_bounds!(vars; lb=..., ub=...)` 复用单个 `Lura.Model`，可在毫秒级完成多工况灵敏度谱、故障注入推演与滚动优化，同时在输入 `NaN`/`Inf` 或 `lb > ub` 时即时触发安全回滚。
