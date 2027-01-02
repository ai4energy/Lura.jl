# `esml-language` 语法全层对照示例（Python `pylura` ↔ Julia `Lura.jl`）

本目录与 `esml-language` 官方 13 层语法规范（`D-skeleton` → `L0`–`L9` → `T-tasks` → `X-use`）一一对应，确保 **ESML v3.0 原生语法 ↔ `pylura` ↔ `Lura.jl`** 三端语义与数值结果严格一致。

| `esml-language` 层级 | 示例编号 | 核心主题 |
|---|---|---|
| `D-skeleton` | `01_D_skeleton` | D-skeleton · ESML v3.0 文档骨架与双态 XML 命名空间 |
| `L0-type-unit` | `02_L0_type_unit` | L0-type-unit · 物理量纲、MPa/kPa 自动单位换算与量纲防错 |
| `L1-expr-equation` | `03_L1_expr_equation` | L1-expr-equation · 非线性代数方程与一阶微分方程 der(x) |
| `L2-discrete` | `04_L2_discrete_bounds` | L2-discrete · 变量上下界与不等式约束 |
| `L3-model` | `05_L3_model_optimize` | L3-model · 完整模型块（参数/决策变量/等式/目标函数） |
| `L4-port` | `06_L4_port_component` | L4-port · 物理端口（FluidPort / ThermalPort）与组件封装 |
| `L5-instance` | `07_L5_instance_system` | L5-instance · 系统实例化（system / inst）多设备并联 |
| `L6-connect` | `08_L6_connect_flowsheet` | L6-connect · 朗肯蒸汽循环端口连接组网 |
| `L7-partition` | `09_L7_partition_multi_unit` | L7-partition · 多子系统顺序/联立分区耦合 |
| `L8-function` | `10_L8_function_props` | L8-function · 内置 6 工质热物性 props 查表与符号反算 |
| `L9-method-schedule` | `11_L9_method_schedule` | L9-method-schedule · 求解器配置、自由度预检 check 与残差校验 |
| `T-tasks` | `12_T_tasks_multi` | T-tasks · 单物理模型显式挂载多任务（Task / run_task） |
| `X-use` | `13_X_use_roundtrip` | X-use · 双向文档复用（to_xml -> load_xml -> run_esml） |
