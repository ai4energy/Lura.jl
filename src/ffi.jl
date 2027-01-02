# ESML 社区求解运行库（如 libesml-3.0.1-20270102-linux-x86_64.so）C-ABI FFI 绑定
# 远端集群求解统一由 `RemoteBackend` 经标准 `/v1/jobs` 协议（POST /v1/jobs -> GET /v1/jobs/{id} -> GET /v1/jobs/{id}/result）实现。

const _LIB_HANDLE = Ref{Ptr{Cvoid}}(C_NULL)
const _LIB_PATH = Ref{String}("")

# 官方社区运行库版本与构建日期（文件名统一采用“版本-日期”标签）
const RUNTIME_VERSION = "3.0.1"
const RUNTIME_DATE = "20270102"
# 官方分发地址（运行库位于 <url>/runtime/，社区库位于 <url>/libraries/）；ESML_SERVER_URL 仅用于远端求解，不参与下载
const DEFAULT_ESML_DIST_URL = "https://www.ai4energy.cn/esml/v3"

# 官方 v3.0.1 社区运行库发布物 SHA-256（与 SHA256SUMS.txt 钉死值一致）
const RUNTIME_SHA256_BY_PLATFORM = Dict{String,String}(
    "linux-x86_64" => "eb6ede4dd6d21df8b22d2b5949350545e5544bca2556f7b3bffb8f356749b3a3",
    "windows-x86_64" => "2d7c17ab5c12375e679b8f7dde8be2ef0a948c7d123153fe5794e27d84758151",
)
const DEFAULT_RUNTIME_SHA256 = get(
    RUNTIME_SHA256_BY_PLATFORM,
    (Sys.iswindows() ? "windows" : Sys.islinux() ? "linux" : Sys.isapple() ? "darwin" : "other") * "-" *
    (Sys.ARCH === :x86_64 ? "x86_64" : String(Sys.ARCH)),
    "",
)

function _file_sha256(path::AbstractString)::String
    return open(path, "r") do io
        lowercase(bytes2hex(SHA.sha256(io)))
    end
end

function _fetch_remote_sha256(base_url::AbstractString, asset::AbstractString)::Union{Nothing,String}
    tmp_sums = tempname()
    try
        Downloads.download(string(rstrip(base_url, '/'), "/SHA256SUMS.txt"), tmp_sums)
        for line in eachline(tmp_sums)
            parts = split(strip(line))
            if length(parts) >= 2 && lstrip(parts[2], '*') == asset && occursin(r"^[0-9a-fA-F]{64}$", parts[1])
                return lowercase(String(parts[1]))
            end
        end
    catch
        return nothing
    finally
        isfile(tmp_sums) && rm(tmp_sums; force=true)
    end
    return nothing
end

"""
    runtime_filename() -> String

返回当前平台带“版本-日期”标签的官方运行库文件名（如 `libesml-3.0.1-20270102-linux-x86_64.so`）。
"""
function runtime_filename()::String
    if Sys.iswindows()
        return "esml-$(RUNTIME_VERSION)-$(RUNTIME_DATE)-windows-x86_64.dll"
    elseif Sys.isapple()
        return "libesml-$(RUNTIME_VERSION)-$(RUNTIME_DATE)-darwin-x86_64.dylib"
    else
        return "libesml-$(RUNTIME_VERSION)-$(RUNTIME_DATE)-linux-x86_64.so"
    end
end

"""
    esml_distribution_bases(subdir) -> Vector{String}

返回官方分发地址（`https://www.ai4energy.cn/esml/v3/<subdir>`）。
"""
function esml_distribution_bases(subdir::AbstractString)::Vector{String}
    return [string(DEFAULT_ESML_DIST_URL, "/", subdir)]
end

# 本地查找顺序：带版本-日期标签的官方文件名优先，兼容早期安装的旧文件名
function _platform_lib_names()::Vector{String}
    if Sys.iswindows()
        return [runtime_filename(), "esml_public.dll"]
    elseif Sys.isapple()
        return [runtime_filename(), "libesml_public.dylib"]
    else
        return [runtime_filename(), "libesml_public.so"]
    end
end

function find_lib()::String
    if !isempty(_LIB_PATH[]) && isfile(_LIB_PATH[])
        return _LIB_PATH[]
    end
    for env_key in ("ESML_PUBLIC_LIB", "ESML_LIB")
        env_path = get(ENV, env_key, "")
        if !isempty(env_path) && isfile(env_path)
            _LIB_PATH[] = env_path
            return env_path
        end
    end
    cache_dir = get(ENV, "ESML_CACHE_DIR", joinpath(homedir(), ".cache", "esml"))
    for name in _platform_lib_names()
        for cand in (normpath(joinpath(@__DIR__, "..", "deps", name)), joinpath(cache_dir, name))
            if isfile(cand)
                _LIB_PATH[] = cand
                return cand
            end
        end
    end
    local_name = runtime_filename()
    sys = Libdl.find_library(["libesml_public", "esml_public"])
    if !isempty(sys)
        _LIB_PATH[] = sys
        return sys
    end
    error(
        "未找到本地 ESML 社区运行库 $(local_name)。（修复建议：请先运行 `Lura.install_runtime()` " *
        "一键下载社区运行库，或设置 `ENV[\"ESML_PUBLIC_LIB\"]`，或启用 `RemoteBackend` 远端求解。）"
    )
end

"""
    install_runtime(; force::Bool=false, cache_dir::AbstractString="", mirror_url::AbstractString="", tag::AbstractString="v3.0.1-runtime", expected_sha256=nothing) -> String

按官方 `https://www.ai4energy.cn/esml/v3/runtime/`（可用 `mirror_url` 指定其他镜像）→
GitHub Release `ai4energy/esml@v3.0.1-runtime` 的顺序下载社区版预编译运行库至 `~/.cache/esml/`，
并在落盘前强制执行 SHA-256 完整性校验（优先显式参数/`ESML_PUBLIC_SHA256`/同源 `SHA256SUMS.txt`，不可达时回退内置平台固定哈希，严禁无校验落盘）。
文件名统一采用“版本-日期”标签（如 `libesml-3.0.1-20270102-linux-x86_64.so` / `esml-3.0.1-20270102-windows-x86_64.dll`）。
本预编译运行库遵循专有免费社区运行库许可（非 Apache-2.0），详见 `RUNTIME_LICENSE.md`。
"""
function install_runtime(;
    force::Bool=false,
    cache_dir::AbstractString="",
    mirror_url::AbstractString="",
    tag::AbstractString="v3.0.1-runtime",
    expected_sha256::Union{Nothing,AbstractString}=nothing,
)::String
    (Sys.islinux() || Sys.iswindows()) || error("当前平台暂无预编译社区运行库，请设置 ENV[\"ESML_PUBLIC_LIB\"] 或使用 RemoteBackend。")
    asset = runtime_filename()
    local_name = asset
    dir = isempty(cache_dir) ? get(ENV, "ESML_CACHE_DIR", joinpath(homedir(), ".cache", "esml")) : String(cache_dir)
    mkpath(dir)
    dest = joinpath(dir, local_name)

    pinned_sha = lowercase(strip(
        expected_sha256 !== nothing ? String(expected_sha256) :
        let ev = strip(get(ENV, "ESML_PUBLIC_SHA256", ""))
            isempty(ev) ? DEFAULT_RUNTIME_SHA256 : ev
        end
    ))

    if isfile(dest) && !force
        if !isempty(pinned_sha)
            got = _file_sha256(dest)
            if got != pinned_sha
                error("已缓存的社区运行库 $(dest) SHA-256 校验和不符（期望 $(pinned_sha)，实际 $(got)）。请调用 `Lura.install_runtime(force=true)` 重新下载。")
            end
        end
        return dest
    end

    bases = isempty(mirror_url) ? esml_distribution_bases("runtime") : [String(rstrip(mirror_url, '/'))]
    push!(bases, string("https://github.com/ai4energy/esml/releases/download/", tag))
    tmp = dest * ".tmp"
    last_err = nothing
    for b in bases
        u = string(b, "/", asset)
        try
            Downloads.download(u, tmp)
            # 显式参数/环境变量优先；否则优先尝试同源 SHA256SUMS.txt，失败则强制回退内置平台固定哈希
            explicit_sha = expected_sha256 !== nothing ? lowercase(strip(String(expected_sha256))) : lowercase(strip(get(ENV, "ESML_PUBLIC_SHA256", "")))
            target_sha = if !isempty(explicit_sha)
                explicit_sha
            else
                remote_sha = _fetch_remote_sha256(b, asset)
                remote_sha !== nothing ? remote_sha : DEFAULT_RUNTIME_SHA256
            end
            isempty(target_sha) && error("缺少当前平台的社区运行库 SHA-256 校验基准，拒绝无校验落盘。")
            actual_sha = _file_sha256(tmp)
            if actual_sha != target_sha
                error("下载的社区运行库 $(asset) SHA-256 校验失败：期望 $(target_sha)，实际 $(actual_sha)（拒绝落盘潜在篡改或损坏文件）。")
            end
            mv(tmp, dest; force=true)
            if _LIB_HANDLE[] != C_NULL && _LIB_PATH[] != dest
                try
                    Libdl.dlclose(_LIB_HANDLE[])
                catch
                end
                _LIB_HANDLE[] = C_NULL
            end
            _LIB_PATH[] = dest
            return dest
        catch err
            last_err = err
            isfile(tmp) && rm(tmp; force=true)
        end
    end
    error("未能从 ESML 官方分发地址或 GitHub Release 验证并安装 $(asset)：$(last_err)")
end

"""
    to_esmlx(m; path=nothing, recipient_key=nothing, expires=nothing)

导出加密模型包 `.esmlx`（商业版与旗舰内核专属功能，当前接口占位）。
用于保护核心机理方程与行业模型库知识产权，由闭源商业/旗舰内核纯内存解密直算。
"""
function to_esmlx(m; path=nothing, recipient_key=nothing, expires=nothing)
    _ = (m, path, recipient_key, expires)
    error(
        ".esmlx 加密模型封装与纯内存解密直算仅面向 Ai4Energy 商业版及旗舰求解内核提供" *
        "（用于保护核心机理方程与行业模型库知识产权）。" *
        "详情请参阅 RUNTIME_LICENSE.md 或联系 mingtao@xjtu.edu.cn。"
    )
end

function _lib_handle()::Ptr{Cvoid}
    if _LIB_HANDLE[] == C_NULL
        _LIB_HANDLE[] = Libdl.dlopen(find_lib())
    end
    return _LIB_HANDLE[]
end

function _take_c_string(handle::Ptr{Cvoid}, ptr::Ptr{Cchar})::String
    ptr == C_NULL && error("ESML 社区求解运行库返回空指针")
    free_sym = Libdl.dlsym(handle, :esml_public_free_string)
    try
        return unsafe_string(ptr)
    finally
        ccall(free_sym, Cvoid, (Ptr{Cchar},), ptr)
    end
end

function _sanitize_kernel_msg(msg::AbstractString)::String
    s = String(msg)
    if occursin("ref_eos", s) || occursin("L4 dispatch", s) || occursin("parse_fluid_library_file", s) || occursin("TXstate", s) || occursin("capability()", s)
        return "所请求的物性状态或工质组合超出本地社区物性内核支持范围，请核查温度/压力/干度是否位于单相或有效饱和区。"
    end
    s = replace(s, r"See\s+`?crate::[^`\s\.;]+`?(?:\(\))?\.?" => "请核查输入物性状态参数。")
    s = replace(s, r"`?crate::[A-Za-z0-9_:]+`?(?:\(\))?" => "内部物性内核")
    return s
end

function _format_kernel_error(code::AbstractString, msg::AbstractString)::String
    c = String(code)
    clean_msg = _sanitize_kernel_msg(msg)
    hint = if c == "ESML-U001"
        "物理量纲不一致（量纲不匹配，修复建议：请检查方程两端变量的物理单位是否匹配，必要时显式乘除单位换算参数）"
    elseif c == "ESML-U002"
        "仿射单位（仿射温度/表压）运算非法（修复建议：两个 degC 温度不可直接相加或乘标量，请改用温差 deltaK 或绝对温标 K）"
    elseif c == "ESML-U005"
        um = match(r"unknown unit\s+'([^']+)'|'([^']+)'|\"([^\"]+)\"", clean_msg)
        bad_u = um === nothing ? nothing : something(um.captures[1], um.captures[2], um.captures[3])
        sug = bad_u === nothing ? nothing : suggest_unit(bad_u)
        sug_part = sug === nothing ? "" : "，您是否想写 \"$(sug)\"？"
        "未知物理单位符号$(sug_part)（修复建议：请使用标准 ESML v3.0 单位如 Pa/kPa/MPa/bar/K/degC/deltaK/kW/MW/kJ/kg）"
    elseif c == "ESML-T001"
        "类型或标识符未解析（修复建议：请检查变量/参数声明及单位拼写）"
    elseif c == "ESML-P000" || c == "ESML-P001" || c == "ESML-P005"
        "ESML 语法解析错误（修复建议：请检查表达式与模型命名是否合规）"
    else
        "内核返回异常（修复建议：请检查输入参数物理域与方程可行性）"
    end
    return "ESML [$c] $(hint): $(clean_msg)"
end

function _take_c_json(handle::Ptr{Cvoid}, ptr::Ptr{Cchar}, op::AbstractString; allow_error::Bool=false)::Dict{String,Any}
    text = _take_c_string(handle, ptr)
    env = _json_parse(text)
    env isa Dict{String,Any} || error("ESML 社区求解运行库 ($op) 返回非 JSON 对象")
    if !allow_error && get(env, "ok", false) !== true
        code = string(something(get(env, "code", ""), ""))
        msg = string(something(get(env, "message", get(env, "error", "求解失败")), "求解失败"))
        error(_format_kernel_error(code, msg))
    end
    return env
end

"""
    engine_version() -> String

返回内置 ESML v3.0 求解内核版本号。
"""
function engine_version()::String
    h = _lib_handle()
    sym = Libdl.dlsym(h, :esml_public_version)
    return _take_c_string(h, ccall(sym, Ptr{Cchar}, ()))
end

"""
    abi_version() -> UInt32

返回本地社区运行库（如 `libesml-3.0.1-20270102-linux-x86_64.so`）的 C-ABI 版本号。
"""
function abi_version()::UInt32
    h = _lib_handle()
    sym = Libdl.dlsym(h, :esml_public_abi_version)
    return ccall(sym, UInt32, ())
end

"""
    allowed_fluids() -> Vector{String}

返回本地内置热物性内核支持的 6 种参考工质清单。
"""
function allowed_fluids()::Vector{String}
    h = _lib_handle()
    sym = Libdl.dlsym(h, :esml_public_allowed_fluids)
    raw = _take_c_string(h, ccall(sym, Ptr{Cchar}, ()))
    parsed = _json_parse(raw)
    return parsed isa AbstractVector ? String[string(x) for x in parsed] : String[]
end

"""
    ffi_check(src::AbstractString) -> Dict{String,Any}

调用 `esml_public_check` 对 ESML-T 或 ESML XML 进行语法、量纲与规模预检（不抛异常，返回原始结果字典）。
"""
function ffi_check(src::AbstractString)::Dict{String,Any}
    h = _lib_handle()
    sym = Libdl.dlsym(h, :esml_public_check)
    bytes = Vector{UInt8}(codeunits(String(src)))
    ptr = GC.@preserve bytes ccall(
        sym,
        Ptr{Cchar},
        (Ptr{UInt8}, Csize_t),
        isempty(bytes) ? Ptr{UInt8}(C_NULL) : pointer(bytes),
        Csize_t(length(bytes)),
    )
    return _take_c_json(h, ptr, "check"; allow_error=true)
end

"""
    ffi_fmt(src::AbstractString; to_xml::Bool=false) -> String

将 ESML-T 紧凑文本格式化，或与标准 ESML v3 XML（`xmlns="https://www.ai4energy.cn/esml/v3"`）双向互转。
"""
function ffi_fmt(src::AbstractString; to_xml::Bool=false)::String
    h = _lib_handle()
    sym = Libdl.dlsym(h, :esml_public_fmt)
    bytes = Vector{UInt8}(codeunits(String(src)))
    ptr = GC.@preserve bytes ccall(
        sym,
        Ptr{Cchar},
        (Ptr{UInt8}, Csize_t, Cint),
        isempty(bytes) ? Ptr{UInt8}(C_NULL) : pointer(bytes),
        Csize_t(length(bytes)),
        Cint(to_xml ? 1 : 0),
    )
    env = _take_c_json(h, ptr, "fmt")
    return String(get(env, "text", ""))
end

"""
    ffi_run(src::AbstractString; task::Union{Nothing,AbstractString}=nothing) -> Dict{String,Any}

使用本地社区运行库（如 `libesml-3.0.1-20270102-linux-x86_64.so`，上限 ≤ 256 变量/方程、≤ 32 优化决策变量）直接内存求解。
"""
function ffi_run(src::AbstractString; task::Union{Nothing,AbstractString}=nothing)::Dict{String,Any}
    h = _lib_handle()
    sym = Libdl.dlsym(h, :esml_public_run)
    src_bytes = Vector{UInt8}(codeunits(String(src)))
    task_bytes = task === nothing ? UInt8[] : Vector{UInt8}(codeunits(String(task)))
    ptr = GC.@preserve src_bytes task_bytes ccall(
        sym,
        Ptr{Cchar},
        (Ptr{UInt8}, Csize_t, Ptr{UInt8}, Csize_t),
        isempty(src_bytes) ? Ptr{UInt8}(C_NULL) : pointer(src_bytes),
        Csize_t(length(src_bytes)),
        isempty(task_bytes) ? Ptr{UInt8}(C_NULL) : pointer(task_bytes),
        Csize_t(length(task_bytes)),
    )
    return _take_c_json(h, ptr, "run")
end

function _ffi_props_tp(prop::AbstractString, fluid::AbstractString, T::Float64, p::Float64)::Float64
    h = _lib_handle()
    pb = Vector{UInt8}(codeunits(String(prop)))
    fb = Vector{UInt8}(codeunits(String(fluid)))
    sym = Libdl.dlsym(h, :esml_public_props_tp)
    ptr = GC.@preserve pb fb ccall(
        sym,
        Ptr{Cchar},
        (Ptr{UInt8}, Csize_t, Ptr{UInt8}, Csize_t, Cdouble, Cdouble),
        pointer(pb), Csize_t(length(pb)),
        pointer(fb), Csize_t(length(fb)),
        Cdouble(T), Cdouble(p),
    )
    env = _take_c_json(h, ptr, "props_tp")
    val = Float64(env["value"])
    isfinite(val) || error("热物性内核返回非有限值 ($val)：prop=$prop, fluid=$fluid, T=$T K, p=$p Pa")
    return val
end

function _ffi_props_tx(prop::AbstractString, fluid::AbstractString, T::Float64, x::Float64)::Float64
    h = _lib_handle()
    pb = Vector{UInt8}(codeunits(String(prop)))
    fb = Vector{UInt8}(codeunits(String(fluid)))
    sym = Libdl.dlsym(h, :esml_public_props_tx)
    ptr = GC.@preserve pb fb ccall(
        sym,
        Ptr{Cchar},
        (Ptr{UInt8}, Csize_t, Ptr{UInt8}, Csize_t, Cdouble, Cdouble),
        pointer(pb), Csize_t(length(pb)),
        pointer(fb), Csize_t(length(fb)),
        Cdouble(T), Cdouble(x),
    )
    env = _take_c_json(h, ptr, "props_tx")
    val = Float64(env["value"])
    isfinite(val) || error("热物性内核返回非有限值 ($val)：prop=$prop, fluid=$fluid, T=$T K, x=$x")
    return val
end

"""
    remote_run(src::AbstractString; host::Union{Nothing,AbstractString}=nothing, task=nothing, timeout::Real=60.0, api_key=nothing) -> Dict{String,Any}

兼容封装：委托 `RemoteBackend` 按标准 `/v1/jobs` 协议向 ESML 远端求解服务提交作业并获取结果。
"""
function remote_run(
    src::AbstractString;
    host::Union{Nothing,AbstractString}=nothing,
    task::Union{Nothing,AbstractString}=nothing,
    timeout::Real=60.0,
    api_key::Union{Nothing,AbstractString}=nothing,
)::Dict{String,Any}
    return run_source(RemoteBackend(host; api_key=api_key, timeout=timeout), src; task=task)
end
