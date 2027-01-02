# 核心类型层级与多重分发代数 AST（AbstractLuraNode <: Number / AbstractBackend）

"""
所有 Lura 符号表达式节点的抽象基类（`<: Number`，但非 `<: Real`，保持与实数分发的完全正交），
天然支持 Julia 原生多重分发、算术重载、广播、`sum`/`prod`、`abs2`/`inv`/`conj`/`\\` 及 `LinearAlgebra.dot` / `A * vars`。
"""
abstract type AbstractLuraNode <: Number end

# 向后兼容旧版别名
const AbstractLuraExpr = AbstractLuraNode

"""
求解后端抽象基类：通过多重分发 `solve!(backend::AbstractBackend, m::Model; ...)` 切换本地或远端求解。
"""
abstract type AbstractBackend end

"""
    LocalBackend()

本地社区运行库（如 `libesml-3.0.1-20270102-linux-x86_64.so`）C-ABI 求解后端（毫秒级内存求解，社区版上限 ≤ 256 变量/方程、≤ 32 优化决策变量）。
"""
struct LocalBackend <: AbstractBackend end

"""
    RemoteBackend(url=nothing; api_key=nothing, timeout=60.0, poll_interval=0.2)

远端 ESML v3.0 集群求解后端，遵循标准 `/v1/jobs` 异步任务协议
（`POST /v1/jobs` → `GET /v1/jobs/{id}` → `GET /v1/jobs/{id}/result`）。

未显式传入 `url` 时，严格只读取环境变量 `ESML_SERVER_URL`（不设任何历史兜底变量）。
"""
struct RemoteBackend <: AbstractBackend
    url::String
    api_key::Union{Nothing,String}
    timeout::Float64
    poll_interval::Float64
    transport::Union{Nothing,Function}
end

function _validate_timeout(timeout::Real)::Float64
    t = Float64(timeout)
    (isfinite(t) && t > 0.0) ||
        throw(ArgumentError("超时参数 timeout 必须为大于 0 的有限实数，收到: $(timeout)。（修复建议：请传入正数，例如 timeout=60.0。）"))
    return t
end

function _validate_remote_url(raw_url::AbstractString)::String
    s = String(raw_url)
    (occursin('\r', s) || occursin('\n', s)) &&
        error("远端 ESML 服务地址格式无效（包含非法换行控制字符）。（修复建议：请提供干净的 http:// 或 https:// 地址。）")
    clean_url = rstrip(strip(s), '/')
    isempty(clean_url) &&
        error("未配置远端 ESML 服务地址：地址为空。（修复建议：请传入 http:// 或 https:// 地址，或设置环境变量 ESML_SERVER_URL。）")
    if !startswith(clean_url, "http://") && !startswith(clean_url, "https://")
        error("远端 ESML 服务地址格式不合法（格式无效），仅支持 http:// 或 https:// 协议，收到: $(clean_url)。（修复建议：请以 http:// 或 https:// 开头。）")
    end
    if occursin('?', clean_url) || occursin('#', clean_url)
        error("远端 ESML 服务地址不允许包含查询参数 (?) 或片段 (#)，收到: $(clean_url)。（修复建议：请仅提供纯净基础地址，例如 https://solver.example.com。）")
    end
    m_url = match(r"^https?://(\[[0-9A-Fa-f:]+\]|[^/\s:]+)(?::(\d+))?(/[^\s]*)?$", clean_url)
    if m_url === nothing
        error("远端 ESML 服务地址格式不合法（格式无效），必须包含有效主机名且不含空白字符，收到: $(clean_url)。（修复建议：示例 https://solver.example.com。）")
    end
    if m_url.captures[2] !== nothing
        port_num = tryparse(Int, m_url.captures[2])
        if port_num === nothing || !(1 <= port_num <= 65535)
            error("远端 ESML 服务地址端口号不合法，端口必须在 1..65535 范围内，收到: $(m_url.captures[2])。（修复建议：请检查 URL 中的端口配置。）")
        end
    end
    return String(clean_url)
end

function RemoteBackend(
    url::Union{Nothing,AbstractString}=nothing;
    api_key::Union{Nothing,AbstractString}=nothing,
    timeout::Real=60.0,
    poll_interval::Real=0.2,
    transport::Union{Nothing,Function}=nothing,
)
    raw_url = url === nothing ? get(ENV, "ESML_SERVER_URL", nothing) : String(url)
    if raw_url === nothing || isempty(strip(raw_url))
        error("未配置远端 ESML 服务地址：未传入 host 且未设置环境变量 ESML_SERVER_URL。（修复建议：请调用 RemoteBackend(\"https://...\") 或设置 ENV[\"ESML_SERVER_URL\"]。）")
    end
    clean_url = _validate_remote_url(raw_url)
    t = _validate_timeout(timeout)
    pi = Float64(poll_interval)
    (isfinite(pi) && pi >= 0.0) ||
        throw(ArgumentError("RemoteBackend 的轮询间隔 poll_interval 必须为非负有限实数，收到: $(poll_interval)。（修复建议：请设为 0.0 或正数，如 0.2。）"))
    resolved_key = if api_key !== nothing
        k = strip(String(api_key))
        isempty(k) ? nothing : String(k)
    else
        env_k = strip(get(ENV, "ESML_API_KEY", ""))
        isempty(env_k) ? nothing : String(env_k)
    end
    return RemoteBackend(clean_url, resolved_key, t, pi, transport)
end

# ---------------------------------------------------------------------------
# AST 节点定义
# ---------------------------------------------------------------------------

struct LuraConst <: AbstractLuraNode
    val::Float64
    function LuraConst(v::Float64)
        isfinite(v) || throw(DomainError(v, "LuraConst 数值必须为有限实数（拒绝 NaN / Inf）。（修复建议：请提供有效实数常量。）"))
        return new(v)
    end
end
LuraConst(v::Real) = LuraConst(Float64(v))

mutable struct LuraParam <: AbstractLuraNode
    name::String
    esml_name::String
    val::Float64
    unit::Union{Nothing,String}
    esml_type::Union{Nothing,String}
end

mutable struct LuraVar <: AbstractLuraNode
    name::String
    esml_name::String
    init::Float64
    lb::Union{Nothing,Float64}
    ub::Union{Nothing,Float64}
    unit::Union{Nothing,String}
    esml_type::Union{Nothing,String}
    val::Float64
    trajectory::Vector{Float64}
end

struct LuraUnary <: AbstractLuraNode
    op::Symbol
    arg::AbstractLuraNode
end

struct LuraBinary <: AbstractLuraNode
    op::Symbol
    lhs::AbstractLuraNode
    rhs::AbstractLuraNode
end

struct LuraPropsCall <: AbstractLuraNode
    mode::Symbol      # :tp | :tx
    prop::String
    fluid::String
    arg1::AbstractLuraNode
    arg2::AbstractLuraNode
end

struct LuraRawExpr <: AbstractLuraNode
    code::String
    LuraRawExpr(s::String) = new(s)
end
LuraRawExpr(s::AbstractString) = LuraRawExpr(String(s))

const LuraExpr = LuraRawExpr

"""
具体符号节点包装类型：用于 `Base.promote` 将不同 `AbstractLuraNode` 子类型（或与实数）收敛到同一具体类型，
全面满足 Julia `Number` 类型提升协议，原生打通 `promote(x, p)` 及 `LinearAlgebra` 通用矩阵运算。
"""
struct LuraNode <: AbstractLuraNode
    node::AbstractLuraNode
    LuraNode(x::LuraNode) = x
    LuraNode(x::AbstractLuraNode) = new(x)
end
LuraNode(x::Real) = LuraNode(_as_node(x))

@inline _unwrap_node(x::LuraNode) = x.node
@inline _unwrap_node(x::AbstractLuraNode) = x

# 保持对象身份哈希与纯正布尔语义（兼容 `x in m.vars`, `Dict`, `Set`, `unique`, `Complex`）
Base.:(==)(a::AbstractLuraNode, b::AbstractLuraNode) = _unwrap_node(a) === _unwrap_node(b)
Base.:(==)(a::LuraConst, b::LuraConst) = a.val == b.val
Base.:(==)(a::LuraNode, b::LuraNode) = a.node == b.node
Base.:(==)(a::LuraNode, b::AbstractLuraNode) = a.node == b
Base.:(==)(a::AbstractLuraNode, b::LuraNode) = a == b.node
Base.:(==)(::AbstractLuraNode, ::Real) = false
Base.:(==)(::Real, ::AbstractLuraNode) = false
Base.:(==)(a::LuraConst, b::Real) = a.val == b
Base.:(==)(a::Real, b::LuraConst) = a == b.val
Base.:(==)(a::LuraNode, b::Real) = a.node == b
Base.:(==)(a::Real, b::LuraNode) = a == b.node
Base.:(==)(::AbstractLuraNode, ::Complex) = false
Base.:(==)(::Complex, ::AbstractLuraNode) = false
Base.:(==)(a::LuraConst, b::Complex) = (a.val == real(b)) && iszero(imag(b))
Base.:(==)(a::Complex, b::LuraConst) = iszero(imag(a)) && (real(a) == b.val)
Base.:(==)(a::LuraNode, b::Complex) = a.node == b
Base.:(==)(a::Complex, b::LuraNode) = a == b.node

Base.isequal(a::LuraVar, b::LuraVar) = a === b
Base.hash(a::LuraVar, h::UInt) = hash(objectid(a), h)
Base.isequal(a::LuraParam, b::LuraParam) = a === b
Base.hash(a::LuraParam, h::UInt) = hash(objectid(a), h)
Base.isequal(a::LuraConst, b::LuraConst) = isequal(a.val, b.val)
Base.isequal(a::LuraConst, b::Real) = isequal(a.val, b)
Base.isequal(a::Real, b::LuraConst) = isequal(a, b.val)
Base.hash(a::LuraConst, h::UInt) = hash(a.val, h)
Base.isequal(a::LuraNode, b::LuraNode) = isequal(a.node, b.node)
Base.isequal(a::LuraNode, b::AbstractLuraNode) = isequal(a.node, b)
Base.isequal(a::AbstractLuraNode, b::LuraNode) = isequal(a, b.node)
Base.isequal(a::LuraNode, b::Real) = isequal(a.node, b)
Base.isequal(a::Real, b::LuraNode) = isequal(a, b.node)
Base.hash(a::LuraNode, h::UInt) = hash(a.node, h)

# 广播、零元/幺元与类型推广支持（零外部依赖兼容 LinearAlgebra.dot / A * vars / promote）
Base.broadcastable(x::AbstractLuraNode) = Ref(x)
Base.zero(::Type{<:AbstractLuraNode}) = LuraConst(0.0)
Base.zero(::Type{LuraNode}) = LuraNode(LuraConst(0.0))
Base.zero(::AbstractLuraNode) = LuraConst(0.0)
Base.one(::Type{<:AbstractLuraNode}) = LuraConst(1.0)
Base.one(::Type{LuraNode}) = LuraNode(LuraConst(1.0))
Base.one(::AbstractLuraNode) = LuraConst(1.0)
Base.conj(x::AbstractLuraNode) = x
Base.adjoint(x::AbstractLuraNode) = x
Base.transpose(x::AbstractLuraNode) = x

Base.promote_rule(::Type{<:AbstractLuraNode}, ::Type{<:AbstractLuraNode}) = LuraNode
Base.promote_rule(::Type{<:AbstractLuraNode}, ::Type{<:Real}) = LuraNode
Base.promote_rule(::Type{Union{}}, ::Type{<:AbstractLuraNode}) = LuraNode
Base.promote_rule(::Type{<:AbstractLuraNode}, ::Type{Union{}}) = LuraNode
Base.convert(::Type{AbstractLuraNode}, x::AbstractLuraNode) = x
Base.convert(::Type{AbstractLuraNode}, x::Real) = _as_node(x)
Base.convert(::Type{LuraNode}, x::LuraNode) = x
Base.convert(::Type{LuraNode}, x::AbstractLuraNode) = LuraNode(x)
Base.convert(::Type{LuraNode}, x::Real) = LuraNode(_as_node(x))

for op in (Base.:+, Base.:-, Base.:*, Base.:/, Base.:^, Base.:\, Base.add_sum, Base.mul_prod)
    @eval begin
        Base.promote_op(::typeof($op), ::Type{<:AbstractLuraNode}, ::Type{<:AbstractLuraNode}) = AbstractLuraNode
        Base.promote_op(::typeof($op), ::Type{<:AbstractLuraNode}, ::Type{<:Real}) = AbstractLuraNode
        Base.promote_op(::typeof($op), ::Type{<:Real}, ::Type{<:AbstractLuraNode}) = AbstractLuraNode
        Base.promote_op(::typeof($op), ::Type{Union{}}, ::Type{Union{}}) = Union{}
        Base.promote_op(::typeof($op), ::Type{Union{}}, ::Type{<:AbstractLuraNode}) = Union{}
        Base.promote_op(::typeof($op), ::Type{<:AbstractLuraNode}, ::Type{Union{}}) = Union{}
    end
end
Base.promote_op(::typeof(Base.abs2), ::Type{<:AbstractLuraNode}) = AbstractLuraNode
Base.promote_op(::typeof(Base.inv), ::Type{<:AbstractLuraNode}) = AbstractLuraNode
Base.promote_op(::typeof(Base.conj), ::Type{<:AbstractLuraNode}) = AbstractLuraNode

# 确保 sum(A; dims=...) / sum(f, A; dims=...) / prod(A; dims=...) 分配抽象节点累加数组（防 LuraConst(::LuraBinary) 报错）
Base.reducedim_init(f, op::Union{typeof(+),typeof(Base.add_sum)}, A::AbstractArray{<:AbstractLuraNode}, region) =
    Base.reducedim_initarray(A, region, zero(AbstractLuraNode), AbstractLuraNode)
Base.reducedim_init(f, op::Union{typeof(*),typeof(Base.mul_prod)}, A::AbstractArray{<:AbstractLuraNode}, region) =
    Base.reducedim_initarray(A, region, one(AbstractLuraNode), AbstractLuraNode)

@inline _as_node(x::LuraNode) = x.node
@inline _as_node(x::AbstractLuraNode) = x
@inline function _as_node(x::Real)
    fv = Float64(x)
    isfinite(fv) || throw(DomainError(x, "模型表达式中不允许出现非有限数值 (NaN / Inf)。（修复建议：请检查参与运算的常量与参数是否为有限实数。）"))
    return LuraConst(fv)
end

# ---------------------------------------------------------------------------
# 方程、任务、求解结果与诊断结构
# ---------------------------------------------------------------------------

struct LuraEq
    lhs::AbstractLuraNode
    op::String   # "=" | "<=" | ">="
    rhs::AbstractLuraNode
    name::Union{Nothing,String}
end

LuraEq(lhs::AbstractLuraNode, op::AbstractString, rhs::AbstractLuraNode; name::Union{Nothing,AbstractString}=nothing) =
    LuraEq(lhs, String(op), rhs, name === nothing ? nothing : String(name))

LuraEq(lhs::AbstractString, op::AbstractString, rhs::AbstractString; name::Union{Nothing,AbstractString}=nothing) =
    LuraEq(LuraRawExpr(String(lhs)), String(op), LuraRawExpr(String(rhs)), name === nothing ? nothing : String(name))

Base.broadcastable(eq::LuraEq) = Ref(eq)

"""
    LuraTask(name, kind; tspan=(0.0, 10.0), dt=0.1, observables=String[])

显式 ESML v3.0 求解任务声明（`kind` 可为 `:steady` / `:simulate` / `:optimize`）。
亦可通过 `Lura.Task(...)` 引用（不导出 `Task` 以免与 `Base.Task` 冲突）。
"""
struct LuraTask
    name::String
    kind::Symbol
    tspan::Tuple{Float64,Float64}
    dt::Float64
    observables::Vector{String}
end

function LuraTask(
    name::AbstractString,
    kind::Symbol=:steady;
    tspan::Tuple{Real,Real}=(0.0, 10.0),
    dt::Real=0.1,
    observables::AbstractVector{<:AbstractString}=String[],
)
    k = Symbol(lowercase(String(kind)))
    k in (:steady, :simulate, :optimize) ||
        throw(ArgumentError("不支持的任务类型 :$(kind)。（修复建议：可选 :steady、:simulate 或 :optimize。）"))
    t0, t1 = Float64(tspan[1]), Float64(tspan[2])
    if k == :simulate && (!isfinite(t0) || !isfinite(t1) || t1 < t0)
        throw(ArgumentError("动态仿真任务时间区间 tspan=($t0, $t1) 无效，起止时间必须为有限实数且终点不能小于起点。（修复建议：请保证 t_start、t_end 为有限实数且 t_end >= t_start。）"))
    end
    dt_f = Float64(dt)
    (isfinite(dt_f) && dt_f > 0.0) ||
        throw(ArgumentError("时间步长 dt=$(dt) 必须为正有限实数。（修复建议：请传入正数，例如 dt=0.1。）"))
    return LuraTask(String(name), k, (t0, t1), dt_f, String[String(o) for o in observables])
end

# 显式别名：允许用户写 Lura.Task(...) 而不遮蔽 Base.Task
const Task = LuraTask

SteadyTask(name::AbstractString="lura_steady"; observables::AbstractVector{<:AbstractString}=String[]) =
    LuraTask(name, :steady; observables=observables)
SimulateTask(name::AbstractString="lura_simulate"; tspan::Tuple{Real,Real}=(0.0, 10.0), dt::Real=0.1, observables::AbstractVector{<:AbstractString}=String[]) =
    LuraTask(name, :simulate; tspan=tspan, dt=dt, observables=observables)
OptimizeTask(name::AbstractString="lura_optimize"; observables::AbstractVector{<:AbstractString}=String[]) =
    LuraTask(name, :optimize; observables=observables)

struct SolveResult
    ok::Bool
    mode::Symbol
    backend::String
    task::String
    elapsed_ms::Float64
    values::Dict{String,Float64}
    units::Dict{String,String}
    times::Vector{Float64}
    trajectories::Dict{String,Vector{Float64}}
    objective::Union{Nothing,Float64}
    raw::Dict{String,Any}
end

Base.getindex(res::SolveResult, v::LuraVar) = res.values[v.name]
Base.getindex(res::SolveResult, k::AbstractString) = res.values[String(k)]
Base.getindex(res::SolveResult, k::Symbol) = res.values[String(k)]
Base.haskey(res::SolveResult, v::LuraVar) = haskey(res.values, v.name)
Base.haskey(res::SolveResult, k::AbstractString) = haskey(res.values, String(k))
Base.haskey(res::SolveResult, k::Symbol) = haskey(res.values, String(k))

struct CheckReport
    ok::Bool
    mode::Symbol
    n_params::Int
    n_vars::Int
    n_eqs::Int
    n_ineqs::Int
    n_bounds::Int
    dof::Int
    exceeds_local_limit::Bool
    kernel_ok::Bool
    kernel_code::Union{Nothing,String}
    kernel_message::String
    warnings::Vector{String}
    errors::Vector{String}
end

struct ResidualEntry
    name::String
    expr::String
    op::String
    lhs_val::Float64
    rhs_val::Float64
    residual::Float64
    abs_residual::Float64
    violation::Float64
    satisfied::Bool
    note::String
end

struct ResidualTable <: AbstractVector{ResidualEntry}
    entries::Vector{ResidualEntry}
    max_abs_residual::Float64
    max_violation::Float64
    all_satisfied::Bool
    atol::Float64
end

Base.size(rt::ResidualTable) = size(rt.entries)
Base.getindex(rt::ResidualTable, i::Int) = rt.entries[i]
function Base.getindex(rt::ResidualTable, key::Union{Symbol,AbstractString})
    ks = String(key)
    idx = findfirst(e -> e.name == ks, rt.entries)
    if idx === nothing
        avail = join([e.name for e in rt.entries], ", ")
        throw(KeyError("残差表中不存在名为 \"$(ks)\" 的方程或约束条目（可用条目：[$(avail)]）。（修复建议：请使用 @constraint/@constraints 具名约束名或遍历 rt.entries。）"))
    end
    return rt.entries[idx]
end
Base.haskey(rt::ResidualTable, key::Union{Symbol,AbstractString}) = any(e -> e.name == String(key), rt.entries)
Base.IndexStyle(::Type{ResidualTable}) = IndexLinear()

# ---------------------------------------------------------------------------
# Model 定义与标识符规范化（含 Unicode 零碰撞映射）
# ---------------------------------------------------------------------------

const _ESML_KEYWORDS = Set{String}([
    "esml", "version", "model", "system", "task", "inst", "param", "var", "decision",
    "eq", "con", "obj", "min", "max", "obs", "init", "tspan", "select", "steady",
    "simulate", "optimize", "der", "props", "true", "false", "if", "else", "and",
    "or", "not", "in", "when", "port", "bind", "connect", "type", "import", "from",
])

const _GREEK_ASCII = Dict{Char,String}(
    'α' => "alpha", 'β' => "beta", 'γ' => "gamma", 'δ' => "delta", 'ε' => "eps", 'ϵ' => "eps",
    'ζ' => "zeta", 'η' => "eta", 'θ' => "theta", 'ϑ' => "theta", 'ι' => "iota", 'κ' => "kappa",
    'λ' => "lambda", 'μ' => "mu", 'ν' => "nu", 'ξ' => "xi", 'π' => "pi",
    'ρ' => "rho", 'ϱ' => "rho", 'σ' => "sigma", 'τ' => "tau", 'υ' => "upsilon", 'φ' => "phi", 'ϕ' => "phi",
    'χ' => "chi", 'ψ' => "psi", 'ω' => "omega",
    'Α' => "Alpha", 'Β' => "Beta", 'Γ' => "Gamma", 'Δ' => "Delta", 'Θ' => "Theta",
    'Λ' => "Lambda", 'Π' => "Pi", 'Σ' => "Sigma", 'Φ' => "Phi", 'Ψ' => "Psi", 'Ω' => "Omega",
)

function _is_valid_ascii_ident(s::AbstractString)::Bool
    isempty(s) && return false
    occursin("__", s) && return false
    bytes = codeunits(s)
    b1 = bytes[1]
    ((b1 >= 0x41 && b1 <= 0x5a) || (b1 >= 0x61 && b1 <= 0x7a) || b1 == 0x5f) || return false
    for i in 2:length(bytes)
        b = bytes[i]
        ((b >= 0x41 && b <= 0x5a) || (b >= 0x61 && b <= 0x7a) || (b >= 0x30 && b <= 0x39) || b == 0x5f) || return false
    end
    return !(s in _ESML_KEYWORDS)
end

function _sanitize_esml_ident(raw::AbstractString; fallback::String="id")::String
    s = String(raw)
    _is_valid_ascii_ident(s) && return s
    has_non_ascii = any(c -> UInt32(c) > 0x7f, s)
    io = IOBuffer()
    has_non_ascii && write(io, "ux_")
    for c in s
        if ('A' <= c <= 'Z') || ('a' <= c <= 'z') || ('0' <= c <= '9') || c == '_'
            write(io, c)
        elseif c == '[' || c == ',' || c == '-' || c == '.' || c == ' '
            write(io, '_')
        elseif c == ']'
            continue
        elseif haskey(_GREEK_ASCII, c)
            Printf.@printf(io, "%s%04x_", _GREEK_ASCII[c], UInt32(c))
        else
            Printf.@printf(io, "u%04x_", UInt32(c))
        end
    end
    out = replace(strip(String(take!(io)), '_'), r"_+" => "_")
    isempty(out) && (out = fallback)
    if !isempty(out) && ('0' <= out[1] <= '9')
        out = "v_" * out
    end
    if out in _ESML_KEYWORDS
        out = out * "_v"
    end
    return String(out)
end

mutable struct Model
    name::String
    backend::AbstractBackend
    params::Vector{LuraParam}
    vars::Vector{LuraVar}
    eqs::Vector{LuraEq}
    objective::Union{Nothing,Tuple{Symbol,AbstractLuraNode}}
    tasks::Vector{LuraTask}
    last_result::Union{Nothing,SolveResult}
    raw_source::Union{Nothing,String}
    _used_esml_names::Set{String}
    _default_timeout::Float64
end

"""
    Model(name="LuraModel"; backend=nothing, remote=false, host=nothing, api_key=nothing, timeout=60.0)

创建 Lura 能源系统建模对象，支持通过 `AbstractBackend` 多重分发选择求解后端：
- `backend=LocalBackend()`（默认）：本地社区运行库（如 `libesml-3.0.1-20270102-linux-x86_64.so`，上限 ≤ 256 变量/方程、≤ 32 优化决策变量）毫秒级求解。
- `backend=RemoteBackend(url; api_key, timeout)`：远端 `/v1/jobs` 集群求解。
- 亦兼容 `remote=true, host=...` 快捷参数（未传 `host` 时严格只读取 `ESML_SERVER_URL`）。
"""
function Model(
    name::AbstractString="LuraModel";
    backend::Union{Nothing,AbstractBackend}=nothing,
    remote::Bool=false,
    host::Union{Nothing,AbstractString}=nothing,
    api_key::Union{Nothing,AbstractString}=nothing,
    timeout::Real=60.0,
)
    t_valid = _validate_timeout(timeout)
    resolved_backend = if backend !== nothing
        backend
    elseif remote || host !== nothing
        RemoteBackend(host; api_key=api_key, timeout=t_valid)
    else
        LocalBackend()
    end
    return Model(
        String(name),
        resolved_backend,
        LuraParam[],
        LuraVar[],
        LuraEq[],
        nothing,
        LuraTask[],
        nothing,
        nothing,
        Set{String}(),
        t_valid,
    )
end

function Base.getproperty(m::Model, sym::Symbol)
    if sym === :remote
        return getfield(m, :backend) isa RemoteBackend
    elseif sym === :host
        b = getfield(m, :backend)
        return b isa RemoteBackend ? b.url : nothing
    elseif sym === :timeout
        b = getfield(m, :backend)
        return b isa RemoteBackend ? b.timeout : getfield(m, :_default_timeout)
    end
    return getfield(m, sym)
end

function _find_model_symbol(m::Model, key::String)
    kn = Base.Unicode.normalize(key, :NFC)
    for v in m.vars
        (v.name == key || v.esml_name == key || Base.Unicode.normalize(v.name, :NFC) == kn) && return v
    end
    for p in m.params
        (p.name == key || p.esml_name == key || Base.Unicode.normalize(p.name, :NFC) == kn) && return p
    end
    return nothing
end

"""
    m[:name] / m["name"]

按变量名或参数名直接索引已注册的 `LuraVar` / `LuraParam`（非常适合 `load_xml` 双向回环后直接读取 `value(m[:T_out])` 或修改初值）。
"""
function Base.getindex(m::Model, key::Union{Symbol,AbstractString})
    ks = String(key)
    obj = _find_model_symbol(m, ks)
    obj === nothing && throw(KeyError("模型 \"$(m.name)\" 中不存在变量或参数 \"$(ks)\"。（修复建议：请检查 m.vars / m.params 中的名称。）"))
    return obj
end

Base.haskey(m::Model, key::Union{Symbol,AbstractString}) = _find_model_symbol(m, String(key)) !== nothing

function _alloc_esml_name!(m::Model, raw_name::AbstractString; fallback::String="v")::String
    base = _sanitize_esml_ident(raw_name; fallback=fallback)
    cand = base
    idx = 2
    while cand in m._used_esml_names
        cand = "$(base)_$(idx)"
        idx += 1
    end
    push!(m._used_esml_names, cand)
    return cand
end

# ---------------------------------------------------------------------------
# 算术运算、初等函数、inv / abs2 / \ / sum / prod 与方程构造符重载
# ---------------------------------------------------------------------------

# 加法零元折叠：消除 (0.0 + expr) AST 噪声，同时防止带物理单位向量做 M * P_mw 时触发 ESML-U001
@inline function _add_nodes(a::AbstractLuraNode, b::AbstractLuraNode)::AbstractLuraNode
    ua, ub = _unwrap_node(a), _unwrap_node(b)
    (ua isa LuraConst && ua.val == 0.0) && return ub
    (ub isa LuraConst && ub.val == 0.0) && return ua
    return LuraBinary(:+, ua, ub)
end

Base.:+(a::AbstractLuraNode, b::AbstractLuraNode) = _add_nodes(a, b)
Base.:+(a::AbstractLuraNode, b::Real) = LuraBinary(:+, _unwrap_node(a), _as_node(b))
Base.:+(a::Real, b::AbstractLuraNode) = LuraBinary(:+, _as_node(a), _unwrap_node(b))

for op in (:-, :*, :/, :^)
    @eval begin
        Base.$op(a::AbstractLuraNode, b::AbstractLuraNode) = LuraBinary($(QuoteNode(op)), _unwrap_node(a), _unwrap_node(b))
        Base.$op(a::AbstractLuraNode, b::Real) = LuraBinary($(QuoteNode(op)), _unwrap_node(a), _as_node(b))
        Base.$op(a::Real, b::AbstractLuraNode) = LuraBinary($(QuoteNode(op)), _as_node(a), _unwrap_node(b))
    end
end

# 消除 AbstractLuraNode <: Number 与 Base.(^)(::Number, ::Integer / ::Rational)、Irrational{:ℯ} 及 Bool 的方法歧义
Base.:^(a::AbstractLuraNode, b::Integer) = LuraBinary(:^, _unwrap_node(a), _as_node(b))
Base.:^(a::AbstractLuraNode, b::Rational) = LuraBinary(:^, _unwrap_node(a), _as_node(b))
Base.:^(::Irrational{:ℯ}, b::AbstractLuraNode) = LuraUnary(:exp, _unwrap_node(b))
Base.:*(a::Bool, b::AbstractLuraNode) = LuraBinary(:*, _as_node(a), _unwrap_node(b))
Base.:*(a::AbstractLuraNode, b::Bool) = LuraBinary(:*, _unwrap_node(a), _as_node(b))
Base.:+(a::Bool, b::AbstractLuraNode) = LuraBinary(:+, _as_node(a), _unwrap_node(b))
Base.:+(a::AbstractLuraNode, b::Bool) = LuraBinary(:+, _unwrap_node(a), _as_node(b))
Base.:-(a::Bool, b::AbstractLuraNode) = LuraBinary(:-, _as_node(a), _unwrap_node(b))
Base.:-(a::AbstractLuraNode, b::Bool) = LuraBinary(:-, _unwrap_node(a), _as_node(b))

# 矩阵-向量 / 矩阵-矩阵乘法（零外部依赖支持 `A * vars` 与 `A * X`，并消解 Matrix{Union{}}/Vector{Union{}} 底层歧义）
function _matvec_mul(A::AbstractMatrix, x::AbstractVector)::Vector{AbstractLuraNode}
    m_rows, n_cols = size(A)
    length(x) == n_cols ||
        throw(DimensionMismatch("矩阵尺寸 ($(m_rows)×$(n_cols)) 与向量长度 ($(length(x))) 不匹配。"))
    out = Vector{AbstractLuraNode}(undef, m_rows)
    for i in 1:m_rows
        if n_cols == 0
            out[i] = LuraConst(0.0)
        else
            acc::AbstractLuraNode = A[i, 1] * x[1]
            for j in 2:n_cols
                acc = acc + A[i, j] * x[j]
            end
            out[i] = acc
        end
    end
    return out
end

Base.:*(A::Matrix{<:Real}, x::Vector{<:AbstractLuraNode}) = _matvec_mul(A, x)
Base.:*(A::Matrix{<:AbstractLuraNode}, x::Vector{<:Real}) = _matvec_mul(A, x)
Base.:*(A::Matrix{<:AbstractLuraNode}, x::Vector{<:AbstractLuraNode}) = _matvec_mul(A, x)
Base.:*(A::Matrix{Union{}}, x::Vector{<:AbstractLuraNode}) = _matvec_mul(A, x)
Base.:*(A::Matrix{<:AbstractLuraNode}, x::Vector{Union{}}) = _matvec_mul(A, x)
Base.:*(A::Matrix{Union{}}, x::Vector{Union{}}) = _matvec_mul(A, x)

function _matmat_mul(A::AbstractMatrix, B::AbstractMatrix)::Matrix{AbstractLuraNode}
    m_rows, k_dim = size(A)
    k_dim2, n_cols = size(B)
    k_dim == k_dim2 ||
        throw(DimensionMismatch("矩阵乘法维度不匹配：($(m_rows)×$(k_dim)) 与 ($(k_dim2)×$(n_cols))。"))
    out = Matrix{AbstractLuraNode}(undef, m_rows, n_cols)
    for j in 1:n_cols, i in 1:m_rows
        if k_dim == 0
            out[i, j] = LuraConst(0.0)
        else
            acc::AbstractLuraNode = A[i, 1] * B[1, j]
            for k in 2:k_dim
                acc = acc + A[i, k] * B[k, j]
            end
            out[i, j] = acc
        end
    end
    return out
end

Base.:*(A::Matrix{<:Real}, B::Matrix{<:AbstractLuraNode}) = _matmat_mul(A, B)
Base.:*(A::Matrix{<:AbstractLuraNode}, B::Matrix{<:Real}) = _matmat_mul(A, B)
Base.:*(A::Matrix{<:AbstractLuraNode}, B::Matrix{<:AbstractLuraNode}) = _matmat_mul(A, B)
Base.:*(A::Matrix{Union{}}, B::Matrix{<:AbstractLuraNode}) = _matmat_mul(A, B)
Base.:*(A::Matrix{<:AbstractLuraNode}, B::Matrix{Union{}}) = _matmat_mul(A, B)
Base.:*(A::Matrix{Union{}}, B::Matrix{Union{}}) = _matmat_mul(A, B)

Base.literal_pow(::typeof(^), a::AbstractLuraNode, ::Val{p}) where {p} =
    LuraBinary(:^, _unwrap_node(a), _as_node(p))
Base.literal_pow(::typeof(^), a::AbstractLuraNode, ::Val{-1}) = inv(a)

Base.inv(a::AbstractLuraNode) = LuraBinary(:/, LuraConst(1.0), _unwrap_node(a))
Base.abs2(a::AbstractLuraNode) = LuraBinary(:^, _unwrap_node(a), LuraConst(2.0))
Base.:\(a::Real, b::AbstractLuraNode) = LuraBinary(:/, _unwrap_node(b), _as_node(a))
Base.:\(a::AbstractLuraNode, b::Real) = LuraBinary(:/, _as_node(b), _unwrap_node(a))
Base.:\(a::AbstractLuraNode, b::AbstractLuraNode) = LuraBinary(:/, _unwrap_node(b), _unwrap_node(a))

Base.:+(a::AbstractLuraNode) = _unwrap_node(a)
Base.:-(a::AbstractLuraNode) = LuraUnary(:-, _unwrap_node(a))

for fn in (:sin, :cos, :tan, :exp, :log, :sqrt, :abs)
    @eval Base.$fn(a::AbstractLuraNode) = LuraUnary($(QuoteNode(fn)), _unwrap_node(a))
end

Base.min(a::AbstractLuraNode, b::AbstractLuraNode) = LuraBinary(:min, _unwrap_node(a), _unwrap_node(b))
Base.min(a::AbstractLuraNode, b::Real) = LuraBinary(:min, _unwrap_node(a), _as_node(b))
Base.min(a::Real, b::AbstractLuraNode) = LuraBinary(:min, _as_node(a), _unwrap_node(b))
Base.max(a::AbstractLuraNode, b::AbstractLuraNode) = LuraBinary(:max, _unwrap_node(a), _unwrap_node(b))
Base.max(a::AbstractLuraNode, b::Real) = LuraBinary(:max, _unwrap_node(a), _as_node(b))
Base.max(a::Real, b::AbstractLuraNode) = LuraBinary(:max, _as_node(a), _unwrap_node(b))

Base.clamp(x::AbstractLuraNode, lo::Real, hi::Real) = min(max(x, lo), hi)
Base.clamp(x::AbstractLuraNode, lo::AbstractLuraNode, hi::Real) = min(max(x, lo), hi)
Base.clamp(x::AbstractLuraNode, lo::Real, hi::AbstractLuraNode) = min(max(x, lo), hi)
Base.clamp(x::AbstractLuraNode, lo::AbstractLuraNode, hi::AbstractLuraNode) = min(max(x, lo), hi)
Base.clamp(x::Real, lo::AbstractLuraNode, hi::Real) = min(max(x, lo), hi)
Base.clamp(x::Real, lo::Real, hi::AbstractLuraNode) = min(max(x, lo), hi)
Base.clamp(x::Real, lo::AbstractLuraNode, hi::AbstractLuraNode) = min(max(x, lo), hi)

"""
    sum(xs::AbstractArray{<:AbstractLuraNode}) -> AbstractLuraNode

对 Lura 变量或表达式数组求和（空数组返回常数 `0.0`）。
"""
function Base.sum(xs::AbstractArray{<:AbstractLuraNode})
    isempty(xs) && return LuraConst(0.0)
    acc::AbstractLuraNode = first(xs)
    for i in (firstindex(xs) + 1):lastindex(xs)
        acc = acc + xs[i]
    end
    return acc
end

"""
    prod(xs::AbstractArray{<:AbstractLuraNode}) -> AbstractLuraNode

对 Lura 变量或表达式数组求积（空数组返回常数 `1.0`）。
"""
function Base.prod(xs::AbstractArray{<:AbstractLuraNode})
    isempty(xs) && return LuraConst(1.0)
    acc::AbstractLuraNode = first(xs)
    for i in (firstindex(xs) + 1):lastindex(xs)
        acc = acc * xs[i]
    end
    return acc
end

"""
    D(v::LuraVar) -> LuraUnary

表示变量 `v` 对时间的一阶导数 `der(v)`。
"""
D(v::LuraVar) = LuraUnary(:der, v)
D(w::LuraNode) = D(w.node)
function D(node::AbstractLuraNode)
    throw(ArgumentError(
        "微分算子 D(...) 仅支持对单个状态变量 LuraVar 求一阶时间导数，收到表达式 `$(display_expr(node))`。" *
        "（修复建议：对复合表达式或高阶导数，请先引入辅助状态变量，如 `z ~ x + y; D(z) ~ ...` 或 `D(x) ~ v; D(v) ~ a`。）"
    ))
end

# 方程与约束构造符：使用 `~` 及 `<=` / `>=`（保留 Base.== 纯正布尔语义以兼容 `x in m.vars`）
Base.:~(a::AbstractLuraNode, b::Union{AbstractLuraNode,Real}) = LuraEq(_unwrap_node(a), "=", _as_node(b))
Base.:~(a::Real, b::AbstractLuraNode) = LuraEq(_as_node(a), "=", _unwrap_node(b))
Base.:(<=)(a::AbstractLuraNode, b::Union{AbstractLuraNode,Real}) = LuraEq(_unwrap_node(a), "<=", _as_node(b))
Base.:(<=)(a::Real, b::AbstractLuraNode) = LuraEq(_as_node(a), "<=", _unwrap_node(b))
Base.:(>=)(a::AbstractLuraNode, b::Union{AbstractLuraNode,Real}) = LuraEq(_unwrap_node(a), ">=", _as_node(b))
Base.:(>=)(a::Real, b::AbstractLuraNode) = LuraEq(_as_node(a), ">=", _unwrap_node(b))

# ---------------------------------------------------------------------------
# 函数式建模注册 API（标量 + 向量/矩阵 VarArray / ParamArray）
# ---------------------------------------------------------------------------

function Param(
    m::Model,
    val::Real;
    name::AbstractString="",
    unit::Union{Nothing,AbstractString}=nothing,
    esml_type::Union{Nothing,AbstractString}=nothing,
)::LuraParam
    fv = Float64(val)
    isfinite(fv) || throw(DomainError(val, "参数值必须为有限实数（拒绝 NaN / Inf）。（修复建议：请提供有效实数常量。）"))
    nm = isempty(name) ? "p$(length(m.params) + 1)" : String(name)
    if any(p -> p.name == nm, m.params) || any(v -> v.name == nm, m.vars)
        throw(ArgumentError("模型 \"$(m.name)\" 中已存在同名变量或参数 \"$(nm)\"。（修复建议：请为每个参数与变量使用唯一名称。）"))
    end
    esml_nm = _alloc_esml_name!(m, nm; fallback="p")
    u = normalize_unit(unit)
    ty = esml_type === nothing ? nothing : String(strip(String(esml_type)))
    p = LuraParam(nm, esml_nm, fv, u, ty)
    push!(m.params, p)
    m.raw_source = nothing
    return p
end

function Var(
    m::Model,
    init::Real=0.0;
    name::AbstractString="",
    lb::Union{Nothing,Real}=nothing,
    ub::Union{Nothing,Real}=nothing,
    unit::Union{Nothing,AbstractString}=nothing,
    esml_type::Union{Nothing,AbstractString}=nothing,
)::LuraVar
    iv = Float64(init)
    isfinite(iv) || throw(DomainError(init, "变量初值必须为有限实数（拒绝 NaN / Inf）。（修复建议：请提供有效初始猜测值。）"))
    lb_f = lb === nothing ? nothing : Float64(lb)
    ub_f = ub === nothing ? nothing : Float64(ub)
    lb_f !== nothing && !isfinite(lb_f) && throw(DomainError(lb, "变量下界 lb 必须为有限实数。（修复建议：无下界请传 lb=nothing。）"))
    ub_f !== nothing && !isfinite(ub_f) && throw(DomainError(ub, "变量上界 ub 必须为有限实数。（修复建议：无上界请传 ub=nothing。）"))
    if lb_f !== nothing && ub_f !== nothing && lb_f > ub_f
        throw(ArgumentError("变量 $(isempty(name) ? "(匿名)" : name) 的下界 ($lb_f) 大于上界 ($ub_f)，无法构造有效可行域。（修复建议：请调整为 lb <= ub。）"))
    end
    nm = isempty(name) ? "x$(length(m.vars) + 1)" : String(name)
    if any(v -> v.name == nm, m.vars) || any(p -> p.name == nm, m.params)
        throw(ArgumentError("模型 \"$(m.name)\" 中已存在同名变量或参数 \"$(nm)\"。（修复建议：请更换唯一变量名。）"))
    end
    esml_nm = _alloc_esml_name!(m, nm; fallback="x")
    u = normalize_unit(unit)
    ty = esml_type === nothing ? nothing : String(strip(String(esml_type)))
    v = LuraVar(nm, esml_nm, iv, lb_f, ub_f, u, ty, iv, Float64[])
    push!(m.vars, v)
    m.raw_source = nothing
    return v
end

"""
    LuraAxisArray{T,N} <: AbstractArray{T,N}

支持按符号键/字符串键（如 `P[:boiler]`、`G[:g1, :t2]`、切片 `M2[:g1, :]`）与标准整数下标（如 `P[1]`）双模索引的
命名轴容器，全面兼容 `sum`、`value`、广播与 `LinearAlgebra` 矩阵运算。
"""
struct LuraAxisArray{T,N,A<:Tuple} <: AbstractArray{T,N}
    data::Array{T,N}
    axes_keys::A
    lookup::NTuple{N,Dict{Any,Int}}
end

function LuraAxisArray(data::Array{T,N}, axes_tuple::NTuple{N,Vector}) where {T,N}
    lookups = ntuple(N) do d
        ax = axes_tuple[d]
        length(ax) == size(data, d) || throw(ArgumentError(
            "LuraAxisArray 第 $(d) 维键数量 ($(length(ax))) 与数组尺寸 ($(size(data, d))) 不一致。" *
            "（修复建议：请确保每维索引键与数组维度一一对应。）"
        ))
        dict = Dict{Any,Int}()
        for (i, k) in enumerate(ax)
            if haskey(dict, k)
                throw(ArgumentError(
                    "命名轴索引包含重复键 `$(repr(k))`。" *
                    "（修复建议：请确保索引集合中的每个设备/节点名称唯一。）"
                ))
            end
            dict[k] = i
        end
        dict
    end
    return LuraAxisArray{T,N,typeof(axes_tuple)}(data, axes_tuple, lookups)
end

Base.size(a::LuraAxisArray) = size(a.data)
Base.IndexStyle(::Type{<:LuraAxisArray}) = IndexLinear()
Base.getindex(a::LuraAxisArray, i::Int) = a.data[i]
Base.getindex(a::LuraAxisArray{T,N}, I::Vararg{Int,N}) where {T,N} = a.data[I...]

function _axis_lookup(a::LuraAxisArray, dim::Int, key)
    idx = get(a.lookup[dim], key, 0)
    if idx == 0
        valid = join(repr.(a.axes_keys[dim]), ", ")
        throw(KeyError(
            "LuraAxisArray 第 $(dim) 维不存在索引键 $(repr(key))（可用键：[$(valid)]）。" *
            "（修复建议：请使用 `axiskeys(arr)` 查看全部合法键名。）"
        ))
    end
    return idx
end

const _AxisKey = Union{Symbol,AbstractString}
const _AxisSliceIdx = Union{Int,_AxisKey,AbstractVector{<:_AxisKey},Colon,AbstractUnitRange{Int},AbstractVector{Int}}

function _resolve_axis_dim(a::LuraAxisArray, dim::Int, idx)
    if idx isa Int
        return (idx, nothing)
    elseif idx isa _AxisKey
        return (_axis_lookup(a, dim, idx), nothing)
    elseif idx isa Colon
        return (Colon(), a.axes_keys[dim])
    elseif idx isa AbstractUnitRange{Int}
        return (idx, a.axes_keys[dim][idx])
    elseif idx isa AbstractVector
        if isempty(idx)
            return (Int[], Any[])
        elseif all(x -> x isa Int, idx)
            iv = Int[x for x in idx]
            return (iv, a.axes_keys[dim][iv])
        elseif all(x -> x isa _AxisKey, idx)
            iv = Int[_axis_lookup(a, dim, k) for k in idx]
            return (iv, collect(idx))
        else
            throw(ArgumentError("LuraAxisArray 第 $(dim) 维索引向量包含混合或不支持元素：$(repr(idx))。"))
        end
    else
        throw(ArgumentError("LuraAxisArray 第 $(dim) 维不支持的索引类型 $(typeof(idx))：$(repr(idx))。"))
    end
end

function _axis_getindex(a::LuraAxisArray{T,N}, idxs::NTuple{N,Any}) where {T,N}
    raw_idxs = Vector{Any}(undef, N)
    kept_axes = Vector{Any}()
    for d in 1:N
        ri, ax = _resolve_axis_dim(a, d, idxs[d])
        raw_idxs[d] = ri
        ax !== nothing && push!(kept_axes, ax)
    end
    res = a.data[raw_idxs...]
    if isempty(kept_axes)
        return res
    end
    arr = res isa Array ? copy(res) : collect(res)
    return _maybe_axis_array(arr, Tuple(kept_axes))
end

Base.getindex(a::LuraAxisArray{T,1}, key::_AxisKey) where {T} =
    a.data[_axis_lookup(a, 1, key)]
Base.getindex(a::LuraAxisArray{T,1}, keys_vec::AbstractVector{<:_AxisKey}) where {T} =
    _axis_getindex(a, (keys_vec,))
Base.getindex(a::LuraAxisArray{T,N}, I::Vararg{_AxisSliceIdx,N}) where {T,N} =
    _axis_getindex(a, I)

Base.Dict(a::LuraAxisArray{T,1}) where {T} = Dict(k => v for (k, v) in zip(a.axes_keys[1], a.data))
function Base.Dict(a::LuraAxisArray{T,N}) where {T,N}
    return Dict(
        ntuple(d -> a.axes_keys[d][ci[d]], N) => a.data[ci]
        for ci in CartesianIndices(a.data)
    )
end
Base.haskey(a::LuraAxisArray{T,1}, key::_AxisKey) where {T} = haskey(a.lookup[1], key)
Base.haskey(a::LuraAxisArray{T,N}, I::Vararg{Any,N}) where {T,N} =
    all(d -> haskey(a.lookup[d], I[d]), 1:N)

"""
    axiskeys(a::LuraAxisArray)

返回 `LuraAxisArray` 的索引键集合（一维返回键向量，多维返回各维键元组）。
"""
axiskeys(a::LuraAxisArray{T,1}) where {T} = a.axes_keys[1]
axiskeys(a::LuraAxisArray) = a.axes_keys

function _has_named_axis(axes_tuple::Tuple)::Bool
    return any(ax -> any(k -> k isa Symbol || k isa AbstractString, ax), axes_tuple)
end

function _maybe_axis_array(arr::Array{T,N}, raw_axes::Tuple) where {T,N}
    axes_tuple = ntuple(d -> collect(raw_axes[d]), N)
    return _has_named_axis(axes_tuple) ? LuraAxisArray(arr, axes_tuple) : arr
end

function _build_typed_dict(::Type{V}, ks::Vector{Any}, vs::Vector{V}) where {V}
    isempty(ks) && return Dict{Any,V}()
    K = mapreduce(typeof, promote_type, ks)
    d = Dict{K,V}()
    sizehint!(d, length(ks))
    for i in eachindex(ks, vs)
        d[ks[i]] = vs[i]
    end
    return d
end

function _normalize_index_axis(d)
    if d isa Integer
        d >= 1 || throw(ArgumentError("数组维度必须为正整数（收到 $(d)）。（修复建议：请使用如 `1:3` 或正整数 `3`。）"))
        return collect(1:d)
    elseif d isa AbstractVector || d isa Tuple
        isempty(d) && throw(ArgumentError("数组索引集合不能为空。（修复建议：请提供非空索引范围，例如 `1:3` 或 `[:g1, :g2]`。）"))
        ax = collect(d)
        seen = Set{Any}()
        for k in ax
            if k in seen
                throw(ArgumentError(
                    "数组索引集合包含重复键 `$(repr(k))`。" *
                    "（修复建议：请确保索引集合中的每个元素/设备名称唯一，例如 `[:g1, :g2]`。）"
                ))
            end
            push!(seen, k)
        end
        return ax
    else
        throw(ArgumentError("不支持的数组索引规格 `$(d)`（类型 $(typeof(d))）。（修复建议：请使用整数范围如 `1:3`、正整数 `3` 或符号键向量如 `[:g1, :g2]`。）"))
    end
end

function _pick_array_attr(attr, idx::CartesianIndex, dims::Tuple, key_tuple::Tuple, label::String, base::String)
    if attr === nothing || attr isa Real
        return attr
    elseif attr isa AbstractDict
        k = length(key_tuple) == 1 ? key_tuple[1] : key_tuple
        if haskey(attr, k)
            return attr[k]
        end
        throw(ArgumentError(
            "向量/数组 `$(base)` 的 `$(label)` 字典缺少键 $(repr(k))。" *
            "（修复建议：请确保字典包含全部索引键，例如 `Dict($(repr(k)) => ...)`。）"
        ))
    elseif attr isa AbstractArray
        if size(attr) == dims
            return attr[idx]
        elseif length(dims) == 1 && length(attr) == dims[1]
            return attr[idx[1]]
        else
            throw(ArgumentError(
                "向量/数组 `$(base)` 的尺寸为 $(dims)，但 `$(label)` 的尺寸为 $(size(attr))。" *
                "（修复建议：请为 `$(label)` 传入标量，或尺寸为 $(dims) 的数组。）"
            ))
        end
    else
        throw(ArgumentError(
            "向量/数组 `$(base)` 的 `$(label)` 参数类型 $(typeof(attr)) 不支持。" *
            "（修复建议：请传入实数标量、数值数组或按索引键映射的 Dict。）"
        ))
    end
end

function _format_idx_label(base::AbstractString, ks::Tuple)::String
    return string(base, "[", join(string.(ks), ","), "]")
end

"""
    ParamArray(m::Model, dims...; name="", val=0.0, unit=nothing, esml_type=nothing) -> Array{LuraParam} | LuraAxisArray{LuraParam}
    ParamArray(m::Model, vals::AbstractArray; name="", unit=nothing, esml_type=nothing) -> Array{LuraParam}

批量注册向量、矩阵或命名键参数（支持标量广播、逐元素数组或按字典赋值）。
"""
function ParamArray(
    m::Model,
    dims...;
    name::AbstractString="",
    val=0.0,
    vals=nothing,
    unit::Union{Nothing,AbstractString}=nothing,
    esml_type::Union{Nothing,AbstractString}=nothing,
)
    isempty(dims) && throw(ArgumentError(
        "ParamArray 至少需要指定一个维度或数值数组。" *
        "（修复建议：例如 `ParamArray(m, 1:3; name=\"c\", val=[1.0, 2.0, 3.0])`。）"
    ))
    eff_val = vals === nothing ? val : vals
    if length(dims) == 1 && dims[1] isa AbstractArray{<:Real} && !(dims[1] isa AbstractUnitRange) && eff_val == 0.0
        v_arr = dims[1]
        axes_list = [collect(1:s) for s in size(v_arr)]
        return _build_param_array(m, axes_list, String(name), v_arr, unit, esml_type)
    end
    axes_list = [_normalize_index_axis(d) for d in dims]
    return _build_param_array(m, axes_list, String(name), eff_val, unit, esml_type)
end

function _build_param_array(m::Model, axes_list::Vector, base_raw::String, val, unit, esml_type)
    base = isempty(base_raw) ? "p$(length(m.params) + 1)" : base_raw
    shape = Tuple(length(a) for a in axes_list)
    arr = Array{LuraParam}(undef, shape)
    for ci in CartesianIndices(shape)
        key_tuple = ntuple(d -> axes_list[d][ci[d]], length(shape))
        nm = _format_idx_label(base, key_tuple)
        v_i = _pick_array_attr(val, ci, shape, key_tuple, "val", base)
        arr[ci] = Param(m, v_i; name=nm, unit=unit, esml_type=esml_type)
    end
    return _maybe_axis_array(arr, Tuple(axes_list))
end

"""
    VarArray(m::Model, dims...; name="", init=0.0, lb=nothing, ub=nothing, unit=nothing, esml_type=nothing) -> Array{LuraVar} | LuraAxisArray{LuraVar}

批量注册向量、矩阵或命名键变量（支持标量、逐元素数组或按字典形式的 `init` / `lb` / `ub`）。
"""
function VarArray(
    m::Model,
    dims...;
    name::AbstractString="",
    init=0.0,
    lb=nothing,
    ub=nothing,
    unit::Union{Nothing,AbstractString}=nothing,
    esml_type::Union{Nothing,AbstractString}=nothing,
)
    isempty(dims) && throw(ArgumentError(
        "VarArray 至少需要指定一个维度。" *
        "（修复建议：例如 `VarArray(m, 1:3; name=\"P\", init=10.0)` 或 `@variables m P[1:3] = 10.0`。）"
    ))
    axes_list = [_normalize_index_axis(d) for d in dims]
    base = isempty(name) ? "x$(length(m.vars) + 1)" : String(name)
    shape = Tuple(length(a) for a in axes_list)
    arr = Array{LuraVar}(undef, shape)
    for ci in CartesianIndices(shape)
        key_tuple = ntuple(d -> axes_list[d][ci[d]], length(shape))
        nm = _format_idx_label(base, key_tuple)
        init_i = _pick_array_attr(init, ci, shape, key_tuple, "start/init", base)
        lb_i = _pick_array_attr(lb, ci, shape, key_tuple, "lb", base)
        ub_i = _pick_array_attr(ub, ci, shape, key_tuple, "ub", base)
        arr[ci] = Var(m, init_i; name=nm, lb=lb_i, ub=ub_i, unit=unit, esml_type=esml_type)
    end
    return _maybe_axis_array(arr, Tuple(axes_list))
end

function _unique_eq_name(m::Model, raw_name::String)::String
    any(e -> e.name == raw_name, m.eqs) || return raw_name
    idx = 2
    cand = "$(raw_name)_$(idx)"
    while any(e -> e.name == cand, m.eqs)
        idx += 1
        cand = "$(raw_name)_$(idx)"
    end
    return cand
end

function Equation!(m::Model, eq::LuraEq; name::Union{Nothing,AbstractString}=nothing)
    raw_nm = name === nothing ? eq.name : String(name)
    final_nm = raw_nm === nothing ? nothing : _unique_eq_name(m, raw_nm)
    final_eq = LuraEq(eq.lhs, eq.op, eq.rhs, final_nm)
    push!(m.eqs, final_eq)
    m.raw_source = nothing
    return final_eq
end

function Equation!(m::Model, eqs::AbstractArray{<:LuraEq}; name::Union{Nothing,AbstractString}=nothing)
    for (idx, eq) in enumerate(eqs)
        raw_nm = name === nothing ? eq.name : "$(name)_$(idx)"
        final_nm = raw_nm === nothing ? nothing : _unique_eq_name(m, raw_nm)
        final_eq = LuraEq(eq.lhs, eq.op, eq.rhs, final_nm)
        push!(m.eqs, final_eq)
    end
    m.raw_source = nothing
    return eqs
end

function Equation!(m::Model, ::Nothing; name::Union{Nothing,AbstractString}=nothing)
    return nothing
end

function Equation!(::Model, bad::Bool; name::Union{Nothing,AbstractString}=nothing)
    throw(ArgumentError(
        "检测到布尔值 `Bool` ($(bad)) 作为方程传入，您可能在宏外部使用了 `==`。" *
        "在 Lura.jl 中，`Base.:(==)` 严格遵循标准 Julia 布尔语义（支持 `x in m.vars` 等容器操作）。" *
        "（修复建议：在宏外请改用 `~` 构造等式如 `Equation!(m, x ~ y)`，或将 `==` 写在 `@equations` / `@constraint` 宏内部。）"
    ))
end

function Equation!(::Model, bs::AbstractArray{Bool}; name::Union{Nothing,AbstractString}=nothing)
    throw(ArgumentError(
        "检测到布尔数组 `$(typeof(bs))` 作为方程传入，您可能在宏外部使用了 `.==`。" *
        "（修复建议：在宏外请改用 `.~` 构造广播等式如 `Equation!(m, y .~ c)`，或将 `.==` 写在 `@equations` / `@constraint` 宏内部。）"
    ))
end

function Equation!(::Model, bad::AbstractLuraNode; name::Union{Nothing,AbstractString}=nothing)
    throw(ArgumentError(
        "Equation! 期望等式或不等式约束（LuraEq），但收到普通表达式 `$(display_expr(bad))`。" *
        "（修复建议：请使用 `~`、`<=` 或 `>=` 构造方程，例如 `Equation!(m, x ~ 1.0)`。）"
    ))
end

function Equation!(::Model, x; name::Union{Nothing,AbstractString}=nothing)
    throw(ArgumentError(
        "无法将类型为 `$(typeof(x))` 的对象注册为方程（收到 `$(repr(x))`）。" *
        "（修复建议：方程需由 `LuraVar` / `LuraParam` 通过 `~`、`<=`、`>=` 或广播 `.~` / `.<=` / `.>=` 构造。）"
    ))
end

"""
    set_value!(p::LuraParam, val::Real) -> LuraParam
    set_value!(ps::AbstractArray{LuraParam}, vals::AbstractArray{<:Real}) -> ps

安全修改参数值（适用于零重建参数扫描），强制校验有限实数护栏（拒绝 `NaN` / `Inf`）。
"""
function set_value!(p::LuraParam, val::Real)::LuraParam
    fv = Float64(val)
    isfinite(fv) || throw(DomainError(val, "参数 \"$(p.name)\" 的新值必须为有限实数（拒绝 NaN / Inf）。（修复建议：请传入有效实数。）"))
    p.val = fv
    return p
end

function set_value!(ps::AbstractArray{LuraParam}, vals::AbstractArray{<:Real})
    length(ps) == length(vals) || throw(DimensionMismatch("参数数组长度 ($(length(ps))) 与新值数组长度 ($(length(vals))) 不一致。"))
    fvals = Float64[Float64(v) for v in vals]
    all(isfinite, fvals) || throw(DomainError(vals, "参数数组新值必须全部为有限实数（拒绝 NaN / Inf）。（修复建议：请核查输入数组。）"))
    for (p, fv) in zip(ps, fvals)
        p.val = fv
    end
    return ps
end

"""
    set_start!(v::LuraVar, val::Real) -> LuraVar
    set_start!(vs::AbstractArray{LuraVar}, vals::AbstractArray{<:Real}) -> vs

安全修改变量初值（适用于热启动 / 灵敏度扫描），强制校验有限实数护栏（拒绝 `NaN` / `Inf`）。
"""
function set_start!(v::LuraVar, val::Real)::LuraVar
    fv = Float64(val)
    isfinite(fv) || throw(DomainError(val, "变量 \"$(v.name)\" 的新初值必须为有限实数（拒绝 NaN / Inf）。（修复建议：请传入有效初始猜测值。）"))
    v.init = fv
    return v
end

function set_start!(vs::AbstractArray{LuraVar}, vals::AbstractArray{<:Real})
    length(vs) == length(vals) || throw(DimensionMismatch("变量数组长度 ($(length(vs))) 与新初值数组长度 ($(length(vals))) 不一致。"))
    fvals = Float64[Float64(v) for v in vals]
    all(isfinite, fvals) || throw(DomainError(vals, "变量数组新初值必须全部为有限实数（拒绝 NaN / Inf）。（修复建议：请核查输入数组。）"))
    for (v, fv) in zip(vs, fvals)
        v.init = fv
    end
    return vs
end

"""
    set_bounds!(v::LuraVar; lb=v.lb, ub=v.ub) -> LuraVar
    set_bounds!(vs::AbstractArray{LuraVar}; lb=..., ub=...) -> vs

安全修改单个或批量变量上下界（与 `set_value!` / `set_start!` 组成零重建热启动三件套），原子校验有限性与 `lb <= ub`。
"""
const _KEEP_BOUND = Ref{Bool}(true)

function set_bounds!(v::LuraVar; lb::Union{Nothing,Real}=v.lb, ub::Union{Nothing,Real}=v.ub)::LuraVar
    lb_f = lb === nothing ? nothing : Float64(lb)
    ub_f = ub === nothing ? nothing : Float64(ub)
    lb_f !== nothing && !isfinite(lb_f) && throw(DomainError(lb, "变量 \"$(v.name)\" 新下界必须为有限实数或 nothing。（修复建议：无下界请传 lb=nothing。）"))
    ub_f !== nothing && !isfinite(ub_f) && throw(DomainError(ub, "变量 \"$(v.name)\" 新上界必须为有限实数或 nothing。（修复建议：无上界请传 ub=nothing。）"))
    if lb_f !== nothing && ub_f !== nothing && lb_f > ub_f
        throw(ArgumentError("变量 \"$(v.name)\" 的新下界 ($(lb_f)) 大于新上界 ($(ub_f))，无法构成有效可行域。（修复建议：请保证 lb <= ub。）"))
    end
    v.lb = lb_f
    v.ub = ub_f
    return v
end

function set_bounds!(vs::AbstractArray{LuraVar}; lb=_KEEP_BOUND, ub=_KEEP_BOUND)
    n = length(vs)
    lbs = Vector{Union{Nothing,Float64}}(undef, n)
    ubs = Vector{Union{Nothing,Float64}}(undef, n)
    if lb isa AbstractArray
        length(lb) == n || throw(DimensionMismatch("变量数组尺寸 ($(size(vs))) 与新下界数组尺寸 ($(size(lb))) 不一致。（修复建议：请传入标量或尺寸匹配的数组。）"))
    end
    if ub isa AbstractArray
        length(ub) == n || throw(DimensionMismatch("变量数组尺寸 ($(size(vs))) 与新上界数组尺寸 ($(size(ub))) 不一致。（修复建议：请传入标量或尺寸匹配的数组。）"))
    end
    for (i, v) in enumerate(vs)
        raw_lb = lb === _KEEP_BOUND ? v.lb : (lb isa AbstractArray ? lb[i] : lb)
        raw_ub = ub === _KEEP_BOUND ? v.ub : (ub isa AbstractArray ? ub[i] : ub)
        lb_f = raw_lb === nothing ? nothing : Float64(raw_lb)
        ub_f = raw_ub === nothing ? nothing : Float64(raw_ub)
        lb_f !== nothing && !isfinite(lb_f) && throw(DomainError(raw_lb, "变量 \"$(v.name)\" 新下界必须为有限实数或 nothing。（修复建议：无下界请传 lb=nothing。）"))
        ub_f !== nothing && !isfinite(ub_f) && throw(DomainError(raw_ub, "变量 \"$(v.name)\" 新上界必须为有限实数或 nothing。（修复建议：无上界请传 ub=nothing。）"))
        if lb_f !== nothing && ub_f !== nothing && lb_f > ub_f
            throw(ArgumentError("变量 \"$(v.name)\" 的新下界 ($(lb_f)) 大于新上界 ($(ub_f))，整批修改已原子拒绝。（修复建议：请保证所有分量均满足 lb <= ub。）"))
        end
        lbs[i] = lb_f
        ubs[i] = ub_f
    end
    for (i, v) in enumerate(vs)
        v.lb = lbs[i]
        v.ub = ubs[i]
    end
    return vs
end

function Objective!(m::Model, expr::Union{AbstractLuraNode,Real}; sense::Union{Symbol,AbstractString}=:min)
    s_low = lowercase(strip(String(sense)))
    s = if s_low in ("max", "maximize")
        :max
    elseif s_low in ("min", "minimize")
        :min
    else
        throw(ArgumentError("无效的优化方向 $(sense)。（修复建议：仅支持 Min / Max 或 :min / :max。）"))
    end
    m.objective = (s, _as_node(expr))
    m.raw_source = nothing
    return m.objective
end

"""
    add_task!(m::Model, task::LuraTask) -> LuraTask
    add_task!(m::Model, name::AbstractString, kind::Symbol=:steady; tspan=(0.0, 10.0), dt=0.1, observables=String[]) -> LuraTask

向模型注册一个显式求解任务（支持同一模型挂接多个稳态 / 动态 / 优化任务）。
"""
function add_task!(m::Model, task::LuraTask)::LuraTask
    idx = findfirst(t -> t.name == task.name, m.tasks)
    if idx === nothing
        push!(m.tasks, task)
    else
        m.tasks[idx] = task
    end
    return task
end

function add_task!(
    m::Model,
    name::AbstractString,
    kind::Symbol=:steady;
    tspan::Tuple{Real,Real}=(0.0, 10.0),
    dt::Real=0.1,
    observables::AbstractVector{<:AbstractString}=String[],
)::LuraTask
    return add_task!(m, LuraTask(name, kind; tspan=tspan, dt=dt, observables=observables))
end

"""
    value(v::LuraVar) -> Float64
    value(p::LuraParam) -> Float64
    value(expr::AbstractLuraNode) -> Float64
    value(m::Model, expr::AbstractLuraNode) -> Float64
    value(xs::AbstractArray{<:AbstractLuraNode}) -> Array{Float64} | LuraAxisArray{Float64}
    value(d::AbstractDict{K,<:AbstractLuraNode}) -> Dict{K,Float64}

读取求解后的数值（多重分发）：
- 对 `LuraVar` / `LuraParam` 返回其声明单位下的当前数值；
- 对任意 `@expression` 或复合代数表达式节点 `AbstractLuraNode` 自动按 SI 基准值（与 `residuals(m)` 一致）精确求值；
- 传入 `value(m, expr)` 时可同时求值经 `load_esml` / `load_xml` 加载得到的 `LuraRawExpr` 表达式；
- 对向量、矩阵、`LuraAxisArray` 命名轴容器与稀疏字典 `Dict` 保持原容器结构返回数值。
"""
value(v::LuraVar) = v.val
value(p::LuraParam) = p.val
value(c::LuraConst) = c.val
value(w::LuraNode) = value(w.node)
value(node::AbstractLuraNode) = eval_node(node, Dict{String,Float64}(), Dict{String,Float64}())
value(m::Model, node::AbstractLuraNode) = eval_node(node, _build_si_env(m; use_init=false), _build_si_derivs(m))
value(xs::LuraAxisArray{<:AbstractLuraNode}) = LuraAxisArray(map(value, xs.data), xs.axes_keys)
value(xs::AbstractArray{<:AbstractLuraNode}) = map(value, xs)
value(d::AbstractDict{K,<:AbstractLuraNode}) where {K} = Dict{K,Float64}(k => value(v) for (k, v) in d)

"""
    value_si(x) -> Float64

按 SI 国际单位制基准返回变量、参数或任意符号表达式的当前数值（便于与 `value(expr)` 一致比对）。
"""
value_si(v::LuraVar) = unit_to_si(v.val, v.unit)
value_si(p::LuraParam) = unit_to_si(p.val, p.unit)
value_si(c::LuraConst) = c.val
value_si(w::LuraNode) = value_si(w.node)
value_si(node::AbstractLuraNode) = eval_node(node, Dict{String,Float64}(), Dict{String,Float64}())
