# ESML v3.0 单位自动推导、规范化与 SI 换算（支持仿射单位 degC / kPag / Pag）

"""
常见书写形式到标准 ESML v3.0 单位字符串的规范化映射。
"""
const _UNIT_ALIASES = Dict{String,String}(
    "°C" => "degC",
    "℃" => "degC",
    "degc" => "degC",
    "m3" => "m^3",
    "m2" => "m^2",
    "kg/m3" => "kg/m^3",
    "m/s2" => "m/s^2",
    "W/(m2*K)" => "W/(m^2*K)",
    "sec" => "s",
    "hr" => "h",
)

"""
ESML v3.0 内核原生量纲类型映射表（与社区求解运行库内置量纲表完全一致）。
"""
const _UNIT_TYPE_MAP = Dict{String,String}(
    # 时间
    "s" => "Time",
    "ms" => "Time",
    "us" => "Time",
    "min" => "Time",
    "h" => "Time",
    "d" => "Time",
    # 温度与温差
    "K" => "Temperature",
    "degC" => "Temperature",
    "deltaK" => "TemperatureDifference",
    # 压力（含表压仿射单位）
    "Pa" => "Pressure",
    "kPa" => "Pressure",
    "MPa" => "Pressure",
    "bar" => "Pressure",
    "Pag" => "Pressure",
    "kPag" => "Pressure",
    # 功率
    "W" => "Power",
    "kW" => "Power",
    "MW" => "Power",
    "GW" => "Power",
    "kJ/s" => "Power",
    # 能量
    "J" => "Energy",
    "kJ" => "Energy",
    "MJ" => "Energy",
    "GJ" => "Energy",
    "Wh" => "Energy",
    "kWh" => "Energy",
    "MWh" => "Energy",
    # 比焓
    "J/kg" => "SpecificEnthalpy",
    "kJ/kg" => "SpecificEnthalpy",
    "MJ/kg" => "SpecificEnthalpy",
    # 质量与质量流量
    "kg" => "Mass",
    "g" => "Mass",
    "kg/s" => "MassFlow",
    # 几何、运动与物性
    "m" => "Length",
    "mm" => "Length",
    "cm" => "Length",
    "km" => "Length",
    "m^3" => "Volume",
    "kg/m^3" => "Density",
    "m/s" => "Velocity",
    "m/s^2" => "Acceleration",
    "rad" => "Angle",
    # 物质的量
    "mol" => "Moles",
    "mol/s" => "MolarFlow",
    "kg/mol" => "MolarMass",
    # 电气
    "A" => "Current",
    "kA" => "Current",
    "V" => "Voltage",
    "kV" => "Voltage",
    "A/V" => "Susceptance",
    # 无量纲与经济性
    "1" => "MassFraction",
    "CUR/kWh" => "EnergyPrice",
    "CUR/MWh" => "EnergyPrice",
    "CUR/h" => "PowerCostRate",
)

"""
ESML v3.0 自定义量纲类型基准单位表：当模型使用下列工程复合单位时，`to_esml` 按需输出
`type <Name> [<base_unit>]`，使内核 8 维量纲引擎原生执行前缀换算与跨物理量推导（杜绝静默剥离单位造成 1000×/3600× 错解）。
"""
const _CUSTOM_ESML_TYPE_BASE = Dict{String,String}(
    "Frequency" => "Hz",
    "Area" => "m^2",
    "VolumeFlow" => "m^3/s",
    "SpecificHeat" => "J/(kg*K)",
    "HeatTransferCoeff" => "W/(m^2*K)",
    "ThermalConductivity" => "W/(m*K)",
    "DynamicViscosity" => "Pa*s",
    "ThermalConductance" => "W/K",
)

"""
由自定义 ESML 量纲类型承载的工程复合单位映射：`unit => (esml_type, emitted_unit)`。
其中 `kHz`/`MHz` 在 ESML 内核中精确映射为等价原生复合单位 `1/ms`（1000 Hz）与 `1/us`（1e6 Hz）。
"""
const _CUSTOM_UNIT_MAP = Dict{String,Tuple{String,String}}(
    "Hz" => ("Frequency", "Hz"),
    "1/s" => ("Frequency", "1/s"),
    "1/ms" => ("Frequency", "1/ms"),
    "1/us" => ("Frequency", "1/us"),
    "kHz" => ("Frequency", "1/ms"),
    "MHz" => ("Frequency", "1/us"),
    "m^2" => ("Area", "m^2"),
    "m^3/s" => ("VolumeFlow", "m^3/s"),
    "m^3/h" => ("VolumeFlow", "m^3/h"),
    "L/s" => ("VolumeFlow", "L/s"),
    "L/min" => ("VolumeFlow", "L/min"),
    "J/(kg*K)" => ("SpecificHeat", "J/(kg*K)"),
    "kJ/(kg*K)" => ("SpecificHeat", "kJ/(kg*K)"),
    "W/(m^2*K)" => ("HeatTransferCoeff", "W/(m^2*K)"),
    "W/(m*K)" => ("ThermalConductivity", "W/(m*K)"),
    "Pa*s" => ("DynamicViscosity", "Pa*s"),
    "W/K" => ("ThermalConductance", "W/K"),
    "kW/K" => ("ThermalConductance", "kW/K"),
    "MW/K" => ("ThermalConductance", "MW/K"),
)

"""
内核无对应量纲符号、仅作标注用途的无前缀兼容白名单（不会与不同缩放前缀静默混算）。
未命中 `_UNIT_TYPE_MAP`、`_CUSTOM_UNIT_MAP` 与此表的拼写错误/未知单位（如 `"Kelvins"`）将保留 `[unit]` 交由内核报 `ESML-U005` 中文诊断。
"""
const _AUX_COMPAT_UNITS = Set{String}([
    "%", "rpm", "deg",
])

"""
各标准单位到 SI 基准单位的线性/仿射换算表 `(scale, offset)`，满足 `si = val * scale + offset`。
用于残差表 `residuals(m)` 与域护栏检查时保持与 ESML 内核一致的国际单位制计算。
"""
const _UNIT_TO_SI = Dict{String,Tuple{Float64,Float64}}(
    "s" => (1.0, 0.0),
    "ms" => (1e-3, 0.0),
    "us" => (1e-6, 0.0),
    "min" => (60.0, 0.0),
    "h" => (3600.0, 0.0),
    "d" => (86400.0, 0.0),
    "K" => (1.0, 0.0),
    "degC" => (1.0, 273.15),
    "deltaK" => (1.0, 0.0),
    "Pa" => (1.0, 0.0),
    "kPa" => (1e3, 0.0),
    "MPa" => (1e6, 0.0),
    "bar" => (1e5, 0.0),
    "Pag" => (1.0, 101325.0),
    "kPag" => (1e3, 101325.0),
    "W" => (1.0, 0.0),
    "kW" => (1e3, 0.0),
    "MW" => (1e6, 0.0),
    "GW" => (1e9, 0.0),
    "kJ/s" => (1e3, 0.0),
    "J" => (1.0, 0.0),
    "kJ" => (1e3, 0.0),
    "MJ" => (1e6, 0.0),
    "GJ" => (1e9, 0.0),
    "Wh" => (3600.0, 0.0),
    "kWh" => (3.6e6, 0.0),
    "MWh" => (3.6e9, 0.0),
    "J/kg" => (1.0, 0.0),
    "kJ/kg" => (1e3, 0.0),
    "MJ/kg" => (1e6, 0.0),
    "kg" => (1.0, 0.0),
    "g" => (1e-3, 0.0),
    "kg/s" => (1.0, 0.0),
    "m" => (1.0, 0.0),
    "mm" => (1e-3, 0.0),
    "cm" => (1e-2, 0.0),
    "km" => (1e3, 0.0),
    "m^3" => (1.0, 0.0),
    "kg/m^3" => (1.0, 0.0),
    "m/s" => (1.0, 0.0),
    "m/s^2" => (1.0, 0.0),
    "rad" => (1.0, 0.0),
    "mol" => (1.0, 0.0),
    "mol/s" => (1.0, 0.0),
    "kg/mol" => (1.0, 0.0),
    "A" => (1.0, 0.0),
    "kA" => (1e3, 0.0),
    "V" => (1.0, 0.0),
    "kV" => (1e3, 0.0),
    "A/V" => (1.0, 0.0),
    "1" => (1.0, 0.0),
    "CUR/kWh" => (1.0 / 3.6e6, 0.0),
    "CUR/MWh" => (1.0 / 3.6e9, 0.0),
    "CUR/h" => (1.0 / 3600.0, 0.0),
    # 自定义 ESML 量纲类型承载的复合工程单位精确 SI 换算系数
    "Hz" => (1.0, 0.0),
    "1/s" => (1.0, 0.0),
    "1/ms" => (1e3, 0.0),
    "1/us" => (1e6, 0.0),
    "kHz" => (1e3, 0.0),
    "MHz" => (1e6, 0.0),
    "m^2" => (1.0, 0.0),
    "m^3/s" => (1.0, 0.0),
    "m^3/h" => (1.0 / 3600.0, 0.0),
    "L/s" => (1e-3, 0.0),
    "L/min" => (1e-3 / 60.0, 0.0),
    "J/(kg*K)" => (1.0, 0.0),
    "kJ/(kg*K)" => (1e3, 0.0),
    "W/(m^2*K)" => (1.0, 0.0),
    "W/(m*K)" => (1.0, 0.0),
    "Pa*s" => (1.0, 0.0),
    "W/K" => (1.0, 0.0),
    "kW/K" => (1e3, 0.0),
    "MW/K" => (1e6, 0.0),
)

"""
    normalize_unit(unit) -> Union{Nothing,String}

将单位字符串规范化为标准 ESML v3.0 写法（如 `"°C"` → `"degC"`，`"m3"` → `"m^3"`）。
"""
function normalize_unit(unit::Union{Nothing,AbstractString})::Union{Nothing,String}
    unit === nothing && return nothing
    s = strip(String(unit))
    isempty(s) && return nothing
    return get(_UNIT_ALIASES, s, s)
end

"""
    infer_esml_type(unit; explicit=nothing) -> Tuple{String, Union{Nothing,String}}

根据单位自动推导 ESML v3.0 量纲类型，并返回 `(esml_type, emitted_unit)`：
- 内置标准单位（如 `MPa` / `degC` / `kJ/kg` / `kW` / `MW` / `kJ/s`）：返回对应具名类型与标准单位；
- 工程复合单位（如 `Hz` / `kHz` / `m^3/h` / `kJ/(kg*K)` / `W/(m^2*K)`）：映射为自定义 ESML 量纲类型（由 `to_esml` 按需声明 `type <Name> [<base>]`），完整参与量纲检查与前缀换算；
- 纯标注无前缀单位（`%` / `rpm` / `deg`）：安全降级为 `("Real", nothing)`；
- 未知或拼写错误单位（如 `Kelvins`）：返回 `("Real", u)` 以触发内核 `ESML-U005` 清晰中文诊断。
"""
function infer_esml_type(unit::Union{Nothing,AbstractString}; explicit::Union{Nothing,AbstractString}=nothing)::Tuple{String,Union{Nothing,String}}
    u = normalize_unit(unit)
    if explicit !== nothing && !isempty(strip(String(explicit)))
        emitted = (u !== nothing && haskey(_CUSTOM_UNIT_MAP, u)) ? _CUSTOM_UNIT_MAP[u][2] : u
        return (String(strip(String(explicit))), emitted)
    end
    u === nothing && return ("Real", nothing)
    if haskey(_UNIT_TYPE_MAP, u)
        return (_UNIT_TYPE_MAP[u], u)
    elseif haskey(_CUSTOM_UNIT_MAP, u)
        return _CUSTOM_UNIT_MAP[u]
    elseif u in _AUX_COMPAT_UNITS
        return ("Real", nothing)
    end
    return ("Real", u)
end

"""
    unit_to_si(val::Real, unit::Union{Nothing,AbstractString}) -> Float64

将数值从给定 ESML 单位换算为 SI 基准值（支持 `degC`/`kPag`/`Pag` 等仿射单位）。
"""
function unit_to_si(val::Real, unit::Union{Nothing,AbstractString})::Float64
    fv = Float64(val)
    u = normalize_unit(unit)
    u === nothing && return fv
    if haskey(_UNIT_TO_SI, u)
        scale, offset = _UNIT_TO_SI[u]
        return fv * scale + offset
    end
    return fv
end

"""
    si_to_unit(si_val::Real, unit::Union{Nothing,AbstractString}) -> Float64

将 SI 基准值换算回目标 ESML 单位。
"""
function si_to_unit(si_val::Real, unit::Union{Nothing,AbstractString})::Float64
    fv = Float64(si_val)
    u = normalize_unit(unit)
    u === nothing && return fv
    if haskey(_UNIT_TO_SI, u)
        scale, offset = _UNIT_TO_SI[u]
        return (fv - offset) / scale
    end
    return fv
end

function _levenshtein(a::String, b::String)::Int
    ca = collect(a)
    cb = collect(b)
    na, nb = length(ca), length(cb)
    na == 0 && return nb
    nb == 0 && return na
    prev = collect(0:nb)
    curr = Vector{Int}(undef, nb + 1)
    for i in 1:na
        curr[1] = i
        for j in 1:nb
            cost = ca[i] == cb[j] ? 0 : 1
            curr[j + 1] = min(prev[j + 1] + 1, curr[j] + 1, prev[j] + cost)
        end
        prev, curr = curr, prev
    end
    return prev[nb + 1]
end

"""
    suggest_units(bad::AbstractString; max_results=3) -> Vector{String}

为拼写错误或未识别的单位字符串返回按相似度排序的标准 ESML v3.0 单位候选列表。
"""
function suggest_units(bad::AbstractString; max_results::Int=3)::Vector{String}
    s = strip(String(bad))
    isempty(s) && return String[]
    low = lowercase(s)
    full_hints = Dict{String,Vector{String}}(
        "kelvin" => ["K"], "kelvins" => ["K"], "celsius" => ["degC", "K"], "degc" => ["degC"],
        "pascal" => ["Pa", "kPa", "MPa"], "pascals" => ["Pa", "kPa", "MPa"],
        "kilopascal" => ["kPa"], "megapascal" => ["MPa"],
        "watt" => ["W", "kW", "MW"], "watts" => ["W", "kW", "MW"],
        "kilowatt" => ["kW"], "megawatt" => ["MW"], "gigawatt" => ["GW"],
        "joule" => ["J", "kJ", "MJ"], "joules" => ["J", "kJ", "MJ"],
        "second" => ["s"], "seconds" => ["s"], "minute" => ["min"], "hour" => ["h"],
    )
    if haskey(full_hints, low)
        hs = full_hints[low]
        return String[hs[1:min(length(hs), max_results)]...]
    end

    candidates = sort!(collect(union(keys(_UNIT_TYPE_MAP), keys(_CUSTOM_UNIT_MAP), _AUX_COMPAT_UNITS)))
    exact_ci = String[u for u in candidates if lowercase(u) == low]
    !isempty(exact_ci) && return exact_ci[1:min(length(exact_ci), max_results)]

    scored = Tuple{Int,Int,String}[]
    max_allow = max(1, min(3, length(low) ÷ 2 + 1))
    for u in candidates
        d_ci = _levenshtein(low, lowercase(u))
        if d_ci <= max_allow
            push!(scored, (d_ci, _levenshtein(s, u), u))
        end
    end
    sort!(scored; by = x -> (x[1], x[2], length(x[3]), x[3]))
    return String[x[3] for x in scored[1:min(length(scored), max_results)]]
end

"""
    suggest_unit(bad::AbstractString) -> Union{Nothing,String}

为拼写错误或未识别的单位字符串查找最相近的标准 ESML v3.0 单位建议（例如 `"Mpa"` → `"MPa"`、`"Kelvins"` → `"K"`）。
"""
function suggest_unit(bad::AbstractString)::Union{Nothing,String}
    cands = suggest_units(bad; max_results=1)
    return isempty(cands) ? nothing : cands[1]
end
