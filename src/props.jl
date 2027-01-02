# 热物性计算与符号 props(...) 反算 + 6 工质严格物理域护栏

const _CANONICAL_FLUIDS = ("water", "air", "co2", "r134a", "nh3", "ch4")

const _FLUID_ALIASES = Dict{String,String}(
    "water" => "water",
    "h2o" => "water",
    "r718" => "water",
    "steam" => "water",
    "air" => "air",
    "r729" => "air",
    "co2" => "co2",
    "carbondioxide" => "co2",
    "r744" => "co2",
    "r134a" => "r134a",
    "nh3" => "nh3",
    "ammonia" => "nh3",
    "r717" => "nh3",
    "ch4" => "ch4",
    "methane" => "ch4",
    "r50" => "ch4",
)

const _PROP_ALIASES = Dict{String,String}(
    "h" => "h",
    "enthalpy" => "h",
    "s" => "s",
    "entropy" => "s",
    "rho" => "rho",
    "d" => "rho",
    "density" => "rho",
    "cp" => "cp",
    "cv" => "cv",
    "u" => "u",
    "mu" => "mu",
    "viscosity" => "mu",
    "dynamic_viscosity" => "mu",
    "k" => "k",
    "lambda" => "k",
    "conductivity" => "k",
    "thermal_conductivity" => "k",
    "a" => "a",
    "psat" => "psat",
    "tsat" => "tsat",
)

"""
6 种参考工质的物理域护栏参数 `(T_triple, T_crit, T_max, p_min, p_crit, p_max)`（单位：K / Pa）：
覆盖所有工质三相点、临界温压与可信低压下限护栏，防止固相/极低温/超低真空区状态方程发散或透传底层内部错误。
"""
const _FLUID_DOMAINS = Dict{String,NamedTuple{(:T_triple, :T_crit, :T_max, :p_min, :p_crit, :p_max),Tuple{Float64,Float64,Float64,Float64,Float64,Float64}}}(
    "water" => (T_triple=273.16,  T_crit=647.096,  T_max=2273.15, p_min=1.0, p_crit=22.064e6,   p_max=100e6),
    "air"   => (T_triple=59.75,   T_crit=132.531,  T_max=2000.0,  p_min=1.0, p_crit=3.786e6,    p_max=100e6),
    "co2"   => (T_triple=216.592, T_crit=304.1282, T_max=1100.0,  p_min=1.0, p_crit=7.3773e6,   p_max=100e6),
    "r134a" => (T_triple=169.85,  T_crit=374.21,   T_max=600.0,   p_min=1.0, p_crit=4.05928e6,  p_max=70e6),
    "nh3"   => (T_triple=195.495, T_crit=405.56,   T_max=700.0,   p_min=1.0, p_crit=11.333e6,   p_max=100e6),
    "ch4"   => (T_triple=90.694,  T_crit=190.564,  T_max=700.0,   p_min=1.0, p_crit=4.5992e6,   p_max=100e6),
)

const _TX_SUPPORTED_FLUIDS = Set{String}(["water"])
const _TX_UNDEFINED_PROPS = Set{String}(["cp", "cv", "a"])

function _normalize_fluid(fluid::Union{AbstractString,Symbol})::String
    key = lowercase(strip(String(fluid)))
    if haskey(_FLUID_ALIASES, key)
        return _FLUID_ALIASES[key]
    end
    throw(ArgumentError("不支持的工质 \"$(fluid)\"。（修复建议：请从 6 种内置参考工质中选择：$(join(_CANONICAL_FLUIDS, ", "))，亦支持别名 ammonia/methane/h2o。）"))
end

function _normalize_prop(prop::Union{AbstractString,Symbol})::String
    key = lowercase(strip(String(prop)))
    if haskey(_PROP_ALIASES, key)
        return _PROP_ALIASES[key]
    end
    throw(ArgumentError("不支持的热物性名称 \"$(prop)\"。（修复建议：支持 h / s / rho / cp / cv / u / mu / k / a / psat / tsat。）"))
end

"""
    _validate_props_tp(fluid, T, p; prop=nothing)

对 `(T, p)` 热物性查询执行全工质物理域护栏检查：
1. 拒绝 `NaN` / `Inf`
2. 拒绝 `T <= 0 K` 与 `p <= 0 Pa`
3. 拒绝低于可信低压下限 `p_min`（防止超低真空区状态方程发散或错落液相/临界密度根）
4. 对全部 6 种工质严格拒绝三相点 `T_triple` 以下极低温（防止固相/极低温区方程发散或内核异常）
5. 拒绝超出参考物性温压上限，并在查询 `psat`/`tsat` 时拒绝超临界区域输入
"""
function _validate_props_tp(fluid::String, T::Float64, p::Float64; prop::Union{Nothing,String}=nothing)
    isfinite(T) || throw(DomainError(T, "热力学温度 T 必须为有限实数 (K)。（修复建议：请提供有效正温标数值，如 T=373.15。）"))
    isfinite(p) || throw(DomainError(p, "绝对压力 p 必须为有限实数 (Pa)。（修复建议：请提供有效正压力数值，如 p=101325.0。）"))
    T > 0.0 || throw(DomainError(T, "热力学温度 T=$(T) K 必须大于绝对零度 (0 K)。（修复建议：请使用开尔文绝对温度 K。）"))
    p > 0.0 || throw(DomainError(p, "绝对压力 p=$(p) Pa 必须大于 0 Pa。（修复建议：请使用绝对压力 Pa。）"))

    dom = _FLUID_DOMAINS[fluid]
    if p < dom.p_min
        throw(DomainError(p, "工质 $(fluid) 的压力 p=$(p) Pa 低于参考物性有效低压下限 ($(dom.p_min) Pa)，超低真空区状态方程会发散或返回非物理密度。（修复建议：请保持 p >= $(dom.p_min) Pa。）"))
    end
    if T < dom.T_triple
        throw(DomainError(T, "工质 $(fluid) 的温度 T=$(T) K 低于三相点 ($(dom.T_triple) K)，物性状态方程在固相/极低温区无效或发散。（修复建议：请保持 T >= $(dom.T_triple) K。）"))
    end
    if T > dom.T_max
        throw(DomainError(T, "工质 $(fluid) 的温度 T=$(T) K 超出参考物性上限 ($(dom.T_max) K)。（修复建议：请将温度控制在 [$(dom.T_triple), $(dom.T_max)] K 内。）"))
    end
    if p > dom.p_max
        throw(DomainError(p, "工质 $(fluid) 的压力 p=$(p) Pa 超出参考物性上限 ($(dom.p_max / 1e6) MPa)。（修复建议：请降低压力至上限以内。）"))
    end
    if prop == "psat" && T >= dom.T_crit
        throw(DomainError(T, "工质 $(fluid) 的温度 T=$(T) K 达到或超过临界温度 ($(dom.T_crit) K)，超临界区不存在饱和蒸汽压 psat。（修复建议：查询 psat 请保持 $(dom.T_triple) <= T < $(dom.T_crit) K。）"))
    end
    if prop == "tsat" && p >= dom.p_crit
        throw(DomainError(p, "工质 $(fluid) 的压力 p=$(p) Pa 达到或超过临界压力 ($(dom.p_crit / 1e6) MPa)，超临界区不存在饱和温度 tsat。（修复建议：查询 tsat 请保持 $(dom.p_min) Pa <= p < $(dom.p_crit / 1e6) MPa。）"))
    end
    return nothing
end

"""
    _validate_props_tx_capability(fluid, prop)

校验两相 `(T, x)` 查询的社区运行库能力边界与物理定义域。
"""
function _validate_props_tx_capability(fluid::String, prop::Union{Nothing,String})
    if !(fluid in _TX_SUPPORTED_FLUIDS)
        throw(ArgumentError(
            "本地社区运行库的两相 `(T, x)` 物性查询目前仅支持工质 `water`，暂不支持 `$(fluid)` 的 `(T, x)` 状态对。" *
            "（修复建议：工质 `$(fluid)` 请改用单相 `(T, p)` 查询或 `psat`/`tsat` 饱和线查询，或通过 RemoteBackend 切换远端旗舰物性内核。）"
        ))
    end
    if prop !== nothing && (prop in _TX_UNDEFINED_PROPS)
        throw(DomainError(
            prop,
            "纯物质两相饱和区 (T, x) 不支持直接查询定压/定容比热容或声速 `$(prop)`（纯物质相变区等压比热容发散且声速依赖两相流型模型）。" *
            "（修复建议：两相区支持 `h`/`s`/`rho`/`u`/`mu`/`k`/`psat`/`tsat`；如需液相/汽相 `$(prop)`，请使用饱和态单相 `(T, p)` 查询。）"
        ))
    end
    return nothing
end

"""
    _validate_props_tx(fluid, T, x; prop=nothing)

对两相 `(T, x)` 热物性查询执行物理域与能力护栏检查：
1. 校验两相工质与物性能力边界
2. 拒绝 `NaN` / `Inf`
3. 拒绝 `T <= 0 K` 与干度越界 `x < 0` 或 `x > 1`
4. 严格要求 `T_triple <= T < T_crit`（两相饱和区有效域）
"""
function _validate_props_tx(fluid::String, T::Float64, x::Float64; prop::Union{Nothing,String}=nothing)
    _validate_props_tx_capability(fluid, prop)
    isfinite(T) || throw(DomainError(T, "热力学温度 T 必须为有限实数 (K)。（修复建议：请提供有效饱和温度。）"))
    isfinite(x) || throw(DomainError(x, "两相干度 x 必须为有限实数。（修复建议：请提供 [0, 1] 区间内的干度。）"))
    T > 0.0 || throw(DomainError(T, "热力学温度 T=$(T) K 必须大于绝对零度 (0 K)。（修复建议：请使用开尔文绝对温度 K。）"))
    (0.0 <= x <= 1.0) || throw(DomainError(x, "两相干度 x=$(x) 越界，必须满足 0 <= x <= 1。（修复建议：饱和液相取 x=0.0，饱和汽相取 x=1.0。）"))

    dom = _FLUID_DOMAINS[fluid]
    if T < dom.T_triple
        throw(DomainError(T, "工质 $(fluid) 两相温度 T=$(T) K 低于三相点 ($(dom.T_triple) K)，两相干度无物理意义且易发散。（修复建议：请保持 $(dom.T_triple) <= T < $(dom.T_crit) K。）"))
    end
    if T >= dom.T_crit
        throw(DomainError(T, "工质 $(fluid) 两相温度 T=$(T) K 达到或超过临界温度 ($(dom.T_crit) K)，超临界区不存在两相干度 x。（修复建议：超临界状态请改用 (T, p) 参数查询。）"))
    end
    return nothing
end

# 位置参数多重分发：纯实数直算 FFI vs 含符号节点构造 LuraPropsCall AST
function _props_tp_dispatch(cprop::String, cfluid::String, T::Real, p::Real)::Float64
    Tf = Float64(T)
    pf = Float64(p)
    _validate_props_tp(cfluid, Tf, pf; prop=cprop)
    return _ffi_props_tp(cprop, cfluid, Tf, pf)
end

function _props_tp_dispatch(cprop::String, cfluid::String, T::Union{AbstractLuraNode,Real}, p::Union{AbstractLuraNode,Real})::LuraPropsCall
    dom = _FLUID_DOMAINS[cfluid]
    if T isa Real
        Tf = Float64(T)
        (isfinite(Tf) && Tf > 0.0) || throw(DomainError(T, "热力学温度 T 必须为大于 0 K 的有限实数。（修复建议：请使用正开尔文温度。）"))
        if Tf < dom.T_triple
            throw(DomainError(T, "工质 $(cfluid) 的温度 T=$(Tf) K 低于三相点 ($(dom.T_triple) K)。（修复建议：请保持 T >= $(dom.T_triple) K。）"))
        end
        if Tf > dom.T_max
            throw(DomainError(T, "工质 $(cfluid) 的温度 T=$(Tf) K 超出参考物性上限 ($(dom.T_max) K)。（修复建议：请将温度控制在 [$(dom.T_triple), $(dom.T_max)] K 内。）"))
        end
        if cprop == "psat" && Tf >= dom.T_crit
            throw(DomainError(T, "工质 $(cfluid) 的温度 T=$(Tf) K 达到或超过临界温度 ($(dom.T_crit) K)，超临界区不存在饱和蒸汽压 psat。"))
        end
    end
    if p isa Real
        pf = Float64(p)
        (isfinite(pf) && pf > 0.0) || throw(DomainError(p, "绝对压力 p 必须为大于 0 Pa 的有限实数。（修复建议：请使用正绝对压力。）"))
        if pf < dom.p_min
            throw(DomainError(p, "工质 $(cfluid) 的压力 p=$(pf) Pa 低于参考物性有效低压下限 ($(dom.p_min) Pa)。（修复建议：请保持 p >= $(dom.p_min) Pa。）"))
        end
        if pf > dom.p_max
            throw(DomainError(p, "工质 $(cfluid) 的压力 p=$(pf) Pa 超出参考物性上限 ($(dom.p_max / 1e6) MPa)。（修复建议：请降低压力至上限以内。）"))
        end
        if cprop == "tsat" && pf >= dom.p_crit
            throw(DomainError(p, "工质 $(cfluid) 的压力 p=$(pf) Pa 达到或超过临界压力 ($(dom.p_crit / 1e6) MPa)，超临界区不存在饱和温度 tsat。"))
        end
    end
    return LuraPropsCall(:tp, cprop, cfluid, _as_node(T), _as_node(p))
end

function _props_tx_dispatch(cprop::String, cfluid::String, T::Real, x::Real)::Float64
    Tf = Float64(T)
    xf = Float64(x)
    _validate_props_tx(cfluid, Tf, xf; prop=cprop)
    return _ffi_props_tx(cprop, cfluid, Tf, xf)
end

function _props_tx_dispatch(cprop::String, cfluid::String, T::Union{AbstractLuraNode,Real}, x::Union{AbstractLuraNode,Real})::LuraPropsCall
    _validate_props_tx_capability(cfluid, cprop)
    dom = _FLUID_DOMAINS[cfluid]
    if T isa Real
        Tf = Float64(T)
        (isfinite(Tf) && Tf > 0.0) || throw(DomainError(T, "热力学温度 T 必须为大于 0 K 的有限实数。（修复建议：请使用正开尔文温度。）"))
        if Tf < dom.T_triple
            throw(DomainError(T, "工质 $(cfluid) 两相温度 T=$(Tf) K 低于三相点 ($(dom.T_triple) K)。（修复建议：请保持 T >= $(dom.T_triple) K。）"))
        end
        if Tf >= dom.T_crit
            throw(DomainError(T, "工质 $(cfluid) 两相温度 T=$(Tf) K 达到或超过临界温度 ($(dom.T_crit) K)。（修复建议：超临界状态请改用 (T, p) 参数。）"))
        end
    end
    if x isa Real
        xf = Float64(x)
        (isfinite(xf) && 0.0 <= xf <= 1.0) || throw(DomainError(x, "两相干度 x=$(xf) 必须在 [0, 1] 区间内。（修复建议：干度取值范围为 0.0 到 1.0。）"))
    end
    return LuraPropsCall(:tx, cprop, cfluid, _as_node(T), _as_node(x))
end

"""
    props(prop, fluid; T, p=nothing, x=nothing) -> Float64 | LuraPropsCall

多重分发物性接口（同时支持**数值直算**与**符号方程嵌入/反算**）：
- 当 `T` 与 `p`（或 `x`）均为实数时：先经过全工质物理域护栏校验，再直接调用本地 6 工质物性内核返回 `Float64`；
- 当 `T`、`p` 或 `x` 任一为 `AbstractLuraNode`（如 `LuraVar` / `LuraParam` / 表达式）时：返回 `LuraPropsCall` 符号节点，可直接写入 `@equations` 进行非线性方程联立与物性反算（支持 `tp` 反求 `T`/`p` 与 `tx` 反求饱和 `T`/`x`）。
"""
function props(
    prop::Union{AbstractString,Symbol},
    fluid::Union{AbstractString,Symbol};
    T::Union{AbstractLuraNode,Real},
    p::Union{Nothing,AbstractLuraNode,Real}=nothing,
    x::Union{Nothing,AbstractLuraNode,Real}=nothing,
)
    (p === nothing) == (x === nothing) &&
        throw(ArgumentError("props 必须且只能同时提供 T 与 p (Pa) 或 x (干度) 二选一（二者之一）。（修复建议：单相查询传 T 与 p，两相查询传 T 与 x。）"))
    cprop = _normalize_prop(prop)
    cfluid = _normalize_fluid(fluid)
    return p !== nothing ? _props_tp_dispatch(cprop, cfluid, T, p) : _props_tx_dispatch(cprop, cfluid, T, x)
end
