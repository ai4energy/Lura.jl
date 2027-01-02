# Ai4Energy ESML v3.0.1 标准组件库统一加载器与双后端求解路由（Lura.Library）

"""
    EsmlDocument(source::String)

承载标准库或外部 ESML v3.0.1 文本/XML 真源的轻量文档包装器。
"""
struct EsmlDocument
    source::String
end
Base.String(d::EsmlDocument) = d.source

"""
    LibraryError(code::String, message::String)

Ai4Energy 标准库加载与路由异常，携带规范中文错误码 `[LURA-LIB-001]` ~ `[LURA-LIB-005]`。
"""
struct LibraryError <: Exception
    code::String
    message::String
end

function Base.showerror(io::IO, e::LibraryError)
    if startswith(e.message, "[$(e.code)]")
        print(io, e.message)
    else
        print(io, "[$(e.code)] ", e.message)
    end
end

"""
    LibraryComponent

Ai4Energy 标准组件库组件对象，聚合 ESML 文档、3NF v2 视觉绑定、参数范围、任务列表与执行路由元数据。
"""
struct LibraryComponent
    component_id::String
    domain::String
    discipline::String
    tier::String
    model_name::String
    root::Union{Nothing,String}
    esml_path::Union{Nothing,String}
    xml_path::Union{Nothing,String}
    document::Union{Nothing,EsmlDocument}
    visual::Union{Nothing,Dict{String,Any}}
    params::Vector{Dict{String,Any}}
    param_defaults::Dict{String,Float64}
    tasks::Vector{Dict{String,Any}}
    variables::Union{Nothing,Int}
    decisions::Int
    fluids::Vector{String}
    execution_profile::Union{Nothing,String}
    is_encrypted::Bool
    esmlx_bytes::Union{Nothing,Vector{UInt8}}
    metadata::Dict{String,Any}
end

module Library

using Base64
using Downloads
using SHA
using ..Lura: EsmlDocument, LibraryComponent, LibraryError, RemoteBackend, esml_distribution_bases,
    RUNTIME_SHA256_BY_PLATFORM, DEFAULT_RUNTIME_SHA256,
    _REMOTE_DONE_STATES, _REMOTE_FAIL_STATES, _validate_remote_url,
    _http_json_request, _json_parse, _json_stringify, _remote_headers, _remote_jobs_base,
    allowed_fluids, ffi_check, ffi_fmt, ffi_run, find_lib

const DEFAULT_LIBRARY_VERSION = "3.0.1"
const LOCAL_MAX_VARIABLES = 256
const LOCAL_MAX_DECISIONS = 32

const _RE_PROPS_FLUID = r"\bprops\.(?:tp|tx)_([a-z0-9]+)_[a-z0-9_]+\b"
const _RE_VAR_DECL = r"(?m)^\s*(?:decision\s+|state\s+)?var\b"
const _RE_DECISION_VAR = r"(?m)^\s*decision\s+var\b"
const _RE_OPTIMIZE_TASK = r"(?m)^\s*task\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*optimize\b"
const _RE_K702_VARS = r"variable count\s*\((\d+)\)"
const _RE_K702_DECS = r"decision\w*\s+count\s*\((\d+)\)"

function _default_cache_base()::String
    env_cache = strip(get(ENV, "ESML_CACHE_DIR", ""))
    if !isempty(env_cache)
        return joinpath(expanduser(env_cache), "libraries")
    end
    if Sys.iswindows()
        local_app = strip(get(ENV, "LOCALAPPDATA", ""))
        if !isempty(local_app)
            return joinpath(local_app, "esml", "libraries")
        end
    end
    return joinpath(homedir(), ".cache", "esml", "libraries")
end

function _path_sep()::Char
    return Sys.iswindows() ? ';' : ':'
end

function _normalize_roots(root=nothing; version::AbstractString=DEFAULT_LIBRARY_VERSION)::Tuple{Vector{String},Vector{String}}
    candidates = String[]
    searched = String[]

    if root !== nothing
        items = root isa AbstractString ? String[String(root)] : String[String(x) for x in root]
        for item in items
            p = abspath(expanduser(item))
            push!(searched, p)
            if isfile(joinpath(p, "catalog.json"))
                push!(candidates, p)
            end
        end
        return (candidates, searched)
    end

    env_paths = strip(get(ENV, "ESML_LIBRARY_PATH", ""))
    if !isempty(env_paths)
        for raw in split(env_paths, _path_sep())
            entry = strip(raw)
            isempty(entry) && continue
            p = abspath(expanduser(entry))
            push!(searched, p)
            if isfile(joinpath(p, "catalog.json"))
                push!(candidates, p)
            end
        end
    end

    cache_ver = abspath(joinpath(_default_cache_base(), String(version)))
    push!(searched, cache_ver)
    if isfile(joinpath(cache_ver, "catalog.json")) && !(cache_ver in candidates)
        push!(candidates, cache_ver)
    end

    return (candidates, searched)
end

function _sha256_file(path::AbstractString)::String
    open(path, "r") do io
        return bytes2hex(SHA.sha256(io))
    end
end

"""
    Lura.Library.verify_runtime_sha256(; expected_sha256=nothing) -> String

在本地求解前校验社区求解运行库（如 `libesml-3.0.1-20270102-linux-x86_64.so`）SHA-256，不符时抛出 `[LURA-LIB-004]`。
"""
function verify_runtime_sha256(; expected_sha256::Union{Nothing,AbstractString}=nothing)::String
    expected = lowercase(strip(
        expected_sha256 !== nothing ? String(expected_sha256) :
        let ev = strip(get(ENV, "ESML_PUBLIC_SHA256", ""))
            isempty(ev) ? DEFAULT_RUNTIME_SHA256 : ev
        end
    ))
    lib_path = try
        find_lib()
    catch err
        throw(LibraryError("LURA-LIB-004", "未找到本地 ESML 社区运行库：$(err)；请执行 Lura.install_runtime() 重新安装。"))
    end
    actual = lowercase(_sha256_file(lib_path))
    if !isempty(expected) && actual != expected
        throw(LibraryError(
            "LURA-LIB-004",
            "本地运行库 $(lib_path) 的 SHA-256 校验和不符：期望 $(expected)，实际 $(actual)。请执行 Lura.install_runtime(force=true) 重新安装官方运行库，或核对 ESML_PUBLIC_SHA256。"
        ))
    end
    return actual
end

function _load_visual_index(root_dir::String)::Dict{String,Dict{String,Any}}
    by_cid = Dict{String,Dict{String,Any}}()
    isdir(root_dir) || return by_cid
    for name in sort!(readdir(root_dir))
        match(r"^[0-9]{2}-", name) === nothing && continue
        vis_file = joinpath(root_dir, name, "visual-3nf.json")
        isfile(vis_file) || continue
        vdata = _json_parse(read(vis_file, String))
        vdata isa Dict{String,Any} || continue
        bindings = get(vdata, "bindings", Any[])
        bindings isa AbstractVector || continue
        for b in bindings
            b isa Dict{String,Any} || continue
            cid = string(get(b, "component_id", ""))
            isempty(cid) || (by_cid[cid] = b)
        end
    end
    return by_cid
end

function _collect_catalog_entries(root=nothing; version::AbstractString=DEFAULT_LIBRARY_VERSION)
    roots, searched = _normalize_roots(root; version=version)
    if isempty(roots)
        throw(LibraryError(
            "LURA-LIB-001",
            "未找到包含 catalog.json 的 ESML 标准库根目录（已检查：$(searched)）。" *
            "请先执行 `Lura.Library.fetch(\"$(version)\")` 下载官方开源社区标准库，或设置环境变量 ESML_LIBRARY_PATH。"
        ))
    end

    merged = Vector{Tuple{Dict{String,Any},String,Union{Nothing,Dict{String,Any}}}}()
    seen_roots = Dict{String,String}()
    for rdir in roots
        cat_data = _json_parse(read(joinpath(rdir, "catalog.json"), String))
        comps = get(cat_data, "components", Any[])
        vis_map = _load_visual_index(rdir)
        for comp in comps
            comp isa Dict{String,Any} || continue
            cid = string(get(comp, "component_id", ""))
            isempty(cid) && continue
            if haskey(seen_roots, cid)
                @warn "检测到重复组件 $(cid)：优先使用 $(seen_roots[cid]) 中的定义，忽略 $(rdir) 中的同名组件。"
                continue
            end
            seen_roots[cid] = rdir
            rec = copy(comp)
            vis_raw = get(vis_map, cid, nothing)
            if vis_raw !== nothing
                rec["display_name"] = string(get(vis_raw, "display_name", get(rec, "model_name", cid)))
                rec["short_desc"] = string(get(vis_raw, "short_desc", ""))
                rec["tag_prefix"] = string(get(vis_raw, "tag_prefix", ""))
                rec["icon_key"] = string(get(vis_raw, "icon_key", ""))
            else
                rec["display_name"] = string(get(rec, "model_name", cid))
                rec["short_desc"] = ""
            end
            push!(merged, (rec, rdir, vis_raw))
        end
    end
    return (merged, roots)
end

"""
    Lura.Library.search(q=""; discipline=nothing, tier=nothing, domain=nothing, root=nothing, version="3.0.1")

按关键词、学科、分级、域检索 Ai4Energy 标准组件库目录。
"""
function search(
    q::AbstractString="";
    discipline::Union{Nothing,AbstractString}=nothing,
    tier::Union{Nothing,AbstractString}=nothing,
    domain::Union{Nothing,AbstractString}=nothing,
    root=nothing,
    version::AbstractString=DEFAULT_LIBRARY_VERSION,
)::Vector{Dict{String,Any}}
    entries, _ = _collect_catalog_entries(root; version=version)
    ql = lowercase(strip(String(q)))
    disc_f = discipline === nothing ? nothing : lowercase(strip(String(discipline)))
    tier_f = tier === nothing ? nothing : lowercase(strip(String(tier)))
    dom_f = domain === nothing ? nothing : lowercase(strip(String(domain)))

    hits = Dict{String,Any}[]
    for (rec, rdir, _) in entries
        if disc_f !== nothing && lowercase(string(get(rec, "discipline", ""))) != disc_f
            continue
        end
        if tier_f !== nothing && lowercase(string(get(rec, "tier", ""))) != tier_f
            continue
        end
        if dom_f !== nothing && lowercase(string(get(rec, "domain", ""))) != dom_f
            continue
        end
        if !isempty(ql)
            hay = lowercase(join([
                string(get(rec, k, "")) for k in (
                    "component_id", "model_name", "domain", "discipline",
                    "display_name", "short_desc", "description", "tag_prefix", "icon_key"
                )
            ], " "))
            occursin(ql, hay) || continue
        end
        out = copy(rec)
        out["root"] = rdir
        push!(hits, out)
    end
    return hits
end

function _extract_fluids(src::AbstractString)::Vector{String}
    fls = Set{String}()
    for m in eachmatch(_RE_PROPS_FLUID, src)
        push!(fls, String(m.captures[1]))
    end
    return sort!(collect(fls))
end

"""
    Lura.Library.from_document(src::AbstractString; component_id="custom/inline:InlineModel", ...) -> LibraryComponent

从内存 ESML 源码构造组件对象（不预设 execution_profile，运行时现场实测规模）。
"""
function from_document(
    src::AbstractString;
    component_id::AbstractString="custom/inline:InlineModel",
    domain::AbstractString="00-core",
    discipline::AbstractString="core",
    tier::AbstractString="community",
    model_name::AbstractString="InlineModel",
)::LibraryComponent
    s = String(src)
    return LibraryComponent(
        String(component_id), String(domain), String(discipline), String(tier), String(model_name),
        nothing, nothing, nothing, EsmlDocument(s), nothing,
        Dict{String,Any}[], Dict{String,Float64}(), Dict{String,Any}[],
        nothing, 0, _extract_fluids(s), nothing, false, nothing, Dict{String,Any}()
    )
end

"""
    Lura.Library.from_esmlx(path::AbstractString; component_id=nothing) -> LibraryComponent

构造只读加密 `.esmlx` 组件句柄（绝不在本地解密，仅支持远端商业求解内核）。
"""
function from_esmlx(path::AbstractString; component_id::Union{Nothing,AbstractString}=nothing)::LibraryComponent
    p = abspath(expanduser(String(path)))
    isfile(p) || throw(LibraryError("LURA-LIB-001", "未找到加密模型包文件：$(p)"))
    raw = read(p)
    stem = splitext(basename(p))[1]
    cid = component_id === nothing ? "commercial/encrypted/$(stem):$(stem)" : String(component_id)
    return LibraryComponent(
        cid, "commercial", "core", "pro", stem,
        nothing, p, nothing, nothing, nothing,
        Dict{String,Any}[], Dict{String,Float64}(), Dict{String,Any}[],
        nothing, 0, String[], "remote_required", true, raw, Dict{String,Any}()
    )
end

"""
    Lura.Library.load(component_id::AbstractString; root=nothing, version="3.0.1") -> LibraryComponent

按 `component_id` 加载标准库组件（返回含 `document` / `visual` / `params` / `tasks` 字段的 `LibraryComponent`）。
"""
function load(
    component_id::AbstractString;
    root=nothing,
    version::AbstractString=DEFAULT_LIBRARY_VERSION,
)::LibraryComponent
    cid = strip(String(component_id))
    endswith(cid, ".esmlx") && return from_esmlx(cid)

    entries, roots = _collect_catalog_entries(root; version=version)
    found = nothing
    for item in entries
        if string(get(item[1], "component_id", "")) == cid
            found = item
            break
        end
    end
    if found === nothing
        throw(LibraryError(
            "LURA-LIB-001",
            "在标准库根目录 $(roots) 中未找到组件 \"$(cid)\"。" *
            "可使用 `Lura.Library.search(...)` 检索可用组件，或执行 `Lura.Library.fetch(\"$(version)\")` 更新社区库。"
        ))
    end

    rec, rdir, vis_raw = found
    esml_rel = string(get(rec, "esml_path", ""))
    esml_abs = joinpath(rdir, esml_rel)
    isfile(esml_abs) || throw(LibraryError("LURA-LIB-001", "组件 $(cid) 声明的源文件不存在：$(esml_abs)"))

    xml_rel = get(rec, "xml_path", nothing)
    xml_abs = (xml_rel isa AbstractString && !isempty(xml_rel)) ? joinpath(rdir, String(xml_rel)) : nothing
    if xml_abs !== nothing && !isfile(xml_abs)
        xml_abs = nothing
    end

    doc = EsmlDocument(read(esml_abs, String))
    pdefs = Dict{String,Float64}()
    raw_pdefs = get(rec, "param_defaults", nothing)
    if raw_pdefs isa Dict{String,Any}
        for (k, v) in raw_pdefs
            v isa Real && (pdefs[String(k)] = Float64(v))
        end
    end

    params = Dict{String,Any}[]
    if vis_raw isa Dict{String,Any}
        for pr in get(vis_raw, "params", Any[])
            pr isa Dict{String,Any} || continue
            item = copy(pr)
            ref = string(get(item, "esml_ref", ""))
            haskey(pdefs, ref) && (item["default"] = pdefs[ref])
            push!(params, item)
        end
    end

    tasks = Dict{String,Any}[]
    for tk in get(rec, "tasks", Any[])
        tk isa Dict{String,Any} && push!(tasks, copy(tk))
    end

    vars_raw = get(rec, "variables", nothing)
    n_vars = vars_raw isa Integer ? Int(vars_raw) : nothing
    decs_raw = get(rec, "decisions", 0)
    n_decs = decs_raw isa Integer ? Int(decs_raw) : 0
    fluids = String[string(x) for x in get(rec, "fluids", Any[])]
    exec_prof = get(rec, "execution_profile", nothing)
    exec_str = exec_prof isa AbstractString ? String(exec_prof) : nothing

    return LibraryComponent(
        cid,
        string(get(rec, "domain", "")),
        string(get(rec, "discipline", "")),
        string(get(rec, "tier", "community")),
        string(get(rec, "model_name", "")),
        rdir,
        esml_abs,
        xml_abs,
        doc,
        vis_raw,
        params,
        pdefs,
        tasks,
        n_vars,
        n_decs,
        fluids,
        exec_str,
        false,
        nothing,
        rec,
    )
end

function _resolve_remote_url(host::Union{Nothing,AbstractString})::Union{Nothing,String}
    # 严格仅认唯一规范环境变量 ESML_SERVER_URL（禁止历史 ESML_SERVER 兜底）
    raw = host !== nothing ? String(host) : get(ENV, "ESML_SERVER_URL", "")
    s = rstrip(strip(raw), '/')
    isempty(s) && return nothing
    try
        return _validate_remote_url(s)
    catch err
        throw(LibraryError("LURA-LIB-005", sprint(showerror, err)))
    end
end

function _evaluate_profile(comp::LibraryComponent)
    allowed = Set{String}(allowed_fluids())
    src = comp.document === nothing ? "" : comp.document.source
    fls = isempty(comp.fluids) ? _extract_fluids(src) : comp.fluids
    bad_fluids = sort!(String[f for f in fls if !(f in allowed)])

    if comp.execution_profile in ("community_local", "remote_required") && comp.variables !== nothing
        n_vars = comp.variables
        n_decs = comp.decisions
        ok_local = (comp.execution_profile == "community_local") &&
                   (n_vars <= LOCAL_MAX_VARIABLES) &&
                   (n_decs <= LOCAL_MAX_DECISIONS) &&
                   isempty(bad_fluids)
        return (ok_local, n_vars, n_decs, fls, bad_fluids, sort!(collect(allowed)))
    end

    n_vars = comp.variables
    n_decs = comp.decisions
    has_opt = match(_RE_OPTIMIZE_TASK, src) !== nothing
    if !isempty(src)
        chk = ffi_check(src)
        v_chk = get(chk, "variables", nothing)
        if v_chk isa Integer
            n_vars = Int(v_chk)
        else
            mv = match(_RE_K702_VARS, string(get(chk, "message", "")))
            mv !== nothing && (n_vars = parse(Int, mv.captures[1]))
        end
        d_chk = get(chk, "decisions", nothing)
        if d_chk isa Integer
            n_decs = Int(d_chk)
        else
            md = match(_RE_K702_DECS, string(get(chk, "message", "")))
            md !== nothing && (n_decs = parse(Int, md.captures[1]))
        end
    end
    if n_vars === nothing
        n_vars = length(collect(eachmatch(_RE_VAR_DECL, src)))
    end
    dec_decls = length(collect(eachmatch(_RE_DECISION_VAR, src)))
    if n_decs == 0 && dec_decls > 0
        n_decs = dec_decls
    elseif has_opt && n_decs == 0 && dec_decls == 0
        n_decs = LOCAL_MAX_DECISIONS + 1
    end

    ok_local = (n_vars <= LOCAL_MAX_VARIABLES) && (n_decs <= LOCAL_MAX_DECISIONS) && isempty(bad_fluids)
    return (ok_local, n_vars, n_decs, fls, bad_fluids, sort!(collect(allowed)))
end

function _remote_submit_and_wait(
    url::String,
    payload::Dict{String,Any};
    api_key::Union{Nothing,AbstractString}=nothing,
    timeout::Real=60.0,
    transport::Union{Nothing,Function}=nothing,
)::Dict{String,Any}
    rb = RemoteBackend(url; api_key=api_key, timeout=timeout, poll_interval=(transport === nothing ? 0.2 : 0.0), transport=transport)
    jobs_url = _remote_jobs_base(rb)
    deadline = time() + rb.timeout

    status, raw = _http_json_request(rb, "POST", jobs_url, _remote_headers(rb; has_body=true), _json_stringify(payload); timeout=rb.timeout)
    status >= 400 && throw(LibraryError("LURA-LIB-005", "远端作业提交失败 HTTP $(status)：$(raw)"))
    sub = _json_parse(raw)
    sub isa Dict{String,Any} || throw(LibraryError("LURA-LIB-005", "远端 POST /v1/jobs 返回非 JSON 对象：$(raw)"))

    sub_state = lowercase(string(something(get(sub, "status", ""), "")))
    if get(sub, "ok", true) === false
        code = something(get(sub, "code", "REMOTE"), "REMOTE")
        msg = something(get(sub, "message", get(sub, "error", "远端求解失败")), "远端求解失败")
        throw(LibraryError("LURA-LIB-005", "远端求解作业同步返回失败 [$(code)]：$(msg)"))
    end
    if sub_state in _REMOTE_FAIL_STATES
        msg = something(get(sub, "error", get(sub, "message", "远端求解失败")), "远端求解失败")
        throw(LibraryError("LURA-LIB-005", "远端作业提交即失败 [$(sub_state)]：$(msg)"))
    end
    if haskey(sub, "observables") && (isempty(sub_state) || sub_state in _REMOTE_DONE_STATES)
        return Dict{String,Any}(
            "ok" => true,
            "backend" => "remote",
            "observables" => get(sub, "observables", Dict{String,Any}()),
            "objective" => get(sub, "objective", nothing),
            "details" => get(sub, "details", Dict{String,Any}()),
            "raw" => sub,
        )
    end
    job_id = get(sub, "job_id", get(sub, "id", nothing))
    (job_id === nothing || isempty(strip(string(job_id)))) &&
        throw(LibraryError("LURA-LIB-005", "远端 POST /v1/jobs 未返回 job_id：$(raw)"))
    jid = string(job_id)

    st_obj = sub
    state = sub_state
    while !(state in _REMOTE_DONE_STATES)
        if state in _REMOTE_FAIL_STATES
            err_msg = something(get(st_obj, "error", get(st_obj, "message", "远端求解失败")), "远端求解失败")
            throw(LibraryError("LURA-LIB-005", "远端作业 $(jid) 执行失败 [$(state)]：$(err_msg)"))
        end
        remaining = deadline - time()
        remaining <= 0.0 && throw(LibraryError("LURA-LIB-005", "远端作业 $(jid) 超时（>$(rb.timeout)s，最后状态：$(isempty(state) ? "unknown" : state)）"))
        rb.poll_interval > 0.0 && sleep(min(rb.poll_interval, remaining))
        rem_poll = deadline - time()
        rem_poll <= 0.0 && throw(LibraryError("LURA-LIB-005", "远端作业 $(jid) 超时（>$(rb.timeout)s，最后状态：$(isempty(state) ? "unknown" : state)）"))
        sc, sr = _http_json_request(rb, "GET", "$(jobs_url)/$(jid)", _remote_headers(rb); timeout=rem_poll)
        sc >= 400 && throw(LibraryError("LURA-LIB-005", "远端状态查询失败 HTTP $(sc)：$(sr)"))
        st_obj = _json_parse(sr)
        st_obj isa Dict{String,Any} || throw(LibraryError("LURA-LIB-005", "远端 GET /v1/jobs/$(jid) 返回非 JSON 对象：$(sr)"))
        if get(st_obj, "ok", true) === false
            code = something(get(st_obj, "code", "REMOTE"), "REMOTE")
            msg = something(get(st_obj, "message", get(st_obj, "error", "远端求解失败")), "远端求解失败")
            throw(LibraryError("LURA-LIB-005", "远端作业 $(jid) 状态返回失败 [$(code)]：$(msg)"))
        end
        state = lowercase(string(something(get(st_obj, "status", ""), "")))
        if state in _REMOTE_FAIL_STATES
            err_msg = something(get(st_obj, "error", get(st_obj, "message", "远端求解失败")), "远端求解失败")
            throw(LibraryError("LURA-LIB-005", "远端作业 $(jid) 执行失败 [$(state)]：$(err_msg)"))
        end
    end

    rem_res = deadline - time()
    rem_res <= 0.0 && throw(LibraryError("LURA-LIB-005", "远端作业 $(jid) 获取结果前已超时（>$(rb.timeout)s）"))
    rc, rr = _http_json_request(rb, "GET", "$(jobs_url)/$(jid)/result", _remote_headers(rb); timeout=rem_res)
    rc >= 400 && throw(LibraryError("LURA-LIB-005", "远端结果获取失败 HTTP $(rc)：$(rr)"))
    res = _json_parse(rr)
    res isa Dict{String,Any} || throw(LibraryError("LURA-LIB-005", "远端 GET /v1/jobs/$(jid)/result 返回非 JSON 对象：$(rr)"))
    if get(res, "ok", true) === false
        throw(LibraryError("LURA-LIB-005", "远端作业 $(jid) 返回失败：$(rr)"))
    end
    inner = get(res, "result", nothing)
    final_obj = inner isa Dict{String,Any} ? inner : res
    if get(final_obj, "ok", true) === false
        throw(LibraryError("LURA-LIB-005", "远端作业 $(jid) 返回失败：$(rr)"))
    end
    return Dict{String,Any}(
        "ok" => true,
        "backend" => "remote",
        "job_id" => jid,
        "observables" => get(final_obj, "observables", Dict{String,Any}()),
        "objective" => get(final_obj, "objective", nothing),
        "details" => get(final_obj, "details", Dict{String,Any}()),
        "raw" => res,
    )
end

function _component_filename(comp::LibraryComponent)::String
    if comp.esml_path !== nothing
        return basename(comp.esml_path)
    end
    stem = split(split(comp.component_id, ':')[1], '/')[end]
    return comp.is_encrypted ? "$(stem).esmlx" : "$(stem).esml"
end

function _default_task(comp::LibraryComponent)::Union{Nothing,String}
    isempty(comp.tasks) && return nothing
    tname = string(get(comp.tasks[1], "name", ""))
    return isempty(tname) ? nothing : tname
end

function run_component(
    comp::LibraryComponent;
    task::Union{Nothing,AbstractString,Symbol}=nothing,
    backend::Union{Symbol,AbstractString}=:auto,
    host::Union{Nothing,AbstractString}=nothing,
    api_key::Union{Nothing,AbstractString}=nothing,
    timeout::Real=60.0,
    verify_runtime::Bool=true,
    expected_sha256::Union{Nothing,AbstractString}=nothing,
    transport::Union{Nothing,Function}=nothing,
)::Dict{String,Any}
    mode = Symbol(lowercase(strip(String(backend))))
    mode in (:auto, :local, :remote) || throw(ArgumentError("不支持的 backend=:$(mode)，可选 :auto / :local / :remote"))
    chosen_task = task === nothing ? _default_task(comp) : String(task)
    remote_url = _resolve_remote_url(host)

    # 规则 1：加密 .esmlx 必须远端
    if comp.is_encrypted
        if mode === :local
            throw(LibraryError(
                "LURA-LIB-003",
                "组件 $(comp.component_id) 为加密模型包（.esmlx），需商业求解内核在内存中解密直算，严禁本地社区运行库解密或执行。"
            ))
        end
        if remote_url === nothing
            code = mode === :remote ? "LURA-LIB-005" : "LURA-LIB-003"
            throw(LibraryError(
                code,
                "加密模型包 $(comp.component_id) 需配置远端商业求解服务 ESML_SERVER_URL 与 ESML_API_KEY，或联系 mingtao@xjtu.edu.cn。"
            ))
        end
        payload = Dict{String,Any}(
            "source_esmlx_b64" => Base64.base64encode(something(comp.esmlx_bytes, UInt8[])),
            "filename" => _component_filename(comp),
        )
        chosen_task !== nothing && (payload["task"] = chosen_task)
        return _remote_submit_and_wait(remote_url, payload; api_key=api_key, timeout=timeout, transport=transport)
    end

    comp.document === nothing && throw(LibraryError("LURA-LIB-001", "组件 $(comp.component_id) 缺少可执行 ESML 源码。"))

    if mode === :remote
        remote_url === nothing && throw(LibraryError(
            "LURA-LIB-005",
            "已指定 backend=:remote，但未配置 ESML_SERVER_URL 与 ESML_API_KEY。"
        ))
        payload = Dict{String,Any}(
            "source_esml" => comp.document.source,
            "filename" => _component_filename(comp),
        )
        chosen_task !== nothing && (payload["task"] = chosen_task)
        return _remote_submit_and_wait(remote_url, payload; api_key=api_key, timeout=timeout, transport=transport)
    end

    # 规则 6：本地运行前校验运行库 SHA-256
    verify_runtime && verify_runtime_sha256(; expected_sha256=expected_sha256)

    # 规则 2 & 3：规模与工质判定
    local_ok, n_vars, n_decs, fls, bad_fluids, allowed = _evaluate_profile(comp)
    if local_ok
        raw = ffi_run(comp.document.source; task=chosen_task)
        return Dict{String,Any}(
            "ok" => true,
            "backend" => "local",
            "observables" => get(raw, "observables", Dict{String,Any}()),
            "objective" => get(raw, "objective", nothing),
            "details" => get(raw, "details", Dict{String,Any}()),
            "raw" => raw,
        )
    end

    if mode === :auto && remote_url !== nothing
        payload = Dict{String,Any}(
            "source_esml" => comp.document.source,
            "filename" => _component_filename(comp),
        )
        chosen_task !== nothing && (payload["task"] = chosen_task)
        return _remote_submit_and_wait(remote_url, payload; api_key=api_key, timeout=timeout, transport=transport)
    end

    reasons = String[]
    n_vars > LOCAL_MAX_VARIABLES && push!(reasons, "变量数 $(n_vars) > 上限 $(LOCAL_MAX_VARIABLES)")
    n_decs > LOCAL_MAX_DECISIONS && push!(reasons, "决策变量数 $(n_decs) > 上限 $(LOCAL_MAX_DECISIONS)")
    !isempty(bad_fluids) && push!(reasons, "工质 $(bad_fluids) 不在社区版内置工质 $(allowed) 内")
    rtext = isempty(reasons) ? "超出本地社区版能力上限" : join(reasons, "；")
    throw(LibraryError(
        "LURA-LIB-002",
        "组件 $(comp.component_id) 超出社区版规模或工质限制（$(rtext)）。请设置 ESML_SERVER_URL 路由至远端服务，或联系 Ai4Energy 商业授权（mingtao@xjtu.edu.cn）。"
    ))
end

"""
    Lura.Library.fetch(version="3.0.1"; repo="ai4energy/esml-libraries", cache_dir="", force=false) -> String

从官方发布源下载 `esml-libraries-<version>.tar.gz` 并按 `SHA256SUMS` 校验后解压至用户缓存目录。
"""
function fetch(
    version::AbstractString=DEFAULT_LIBRARY_VERSION;
    repo::AbstractString="ai4energy/esml-libraries",
    mirror_url::AbstractString="",
    cache_dir::AbstractString="",
    force::Bool=false,
)::String
    ver = strip(String(version))
    base_dir = isempty(cache_dir) ? _default_cache_base() : abspath(expanduser(String(cache_dir)))
    dest_dir = joinpath(base_dir, ver)
    if isfile(joinpath(dest_dir, "catalog.json")) && !force
        return dest_dir
    end
    mkpath(base_dir)
    archive = "esml-libraries-$(ver).tar.gz"
    tag = startswith(ver, "v") ? ver : "v$(ver)"
    bases = String[]
    if isempty(mirror_url)
        append!(bases, esml_distribution_bases("libraries"))
    else
        push!(bases, rstrip(String(mirror_url), '/'))
    end
    push!(bases, "https://github.com/$(repo)/releases/download/$(tag)")

    tmp_tar = joinpath(base_dir, ".$(archive).tmp")
    tmp_dir = joinpath(base_dir, ".extract-$(ver).tmp")
    last_err = nothing
    for b in bases
        expected_sha = nothing
        sums_tmp = joinpath(base_dir, ".SHA256SUMS.tmp")
        try
            Downloads.download("$(b)/SHA256SUMS", sums_tmp)
            for line in eachline(sums_tmp)
                parts = split(strip(line))
                if length(parts) >= 2 && lstrip(parts[2], '*') == archive
                    expected_sha = lowercase(parts[1])
                    break
                end
            end
        catch
            expected_sha = nothing
        finally
            isfile(sums_tmp) && rm(sums_tmp; force=true)
        end

        try
            Downloads.download("$(b)/$(archive)", tmp_tar)
            if expected_sha !== nothing
                got = lowercase(_sha256_file(tmp_tar))
                if got != expected_sha
                    throw(LibraryError("LURA-LIB-004", "归档 $(archive) SHA-256 校验失败：期望 $(expected_sha)，实际 $(got)"))
                end
            end
            isdir(tmp_dir) && rm(tmp_dir; recursive=true, force=true)
            mkpath(tmp_dir)
            Base.run(`tar -xzf $(tmp_tar) -C $(tmp_dir)`)
            extracted = tmp_dir
            if !isfile(joinpath(extracted, "catalog.json"))
                for sub in readdir(tmp_dir; join=true)
                    if isdir(sub) && isfile(joinpath(sub, "catalog.json"))
                        extracted = sub
                        break
                    end
                end
            end
            isfile(joinpath(extracted, "catalog.json")) || throw(LibraryError("LURA-LIB-001", "下载归档缺少 catalog.json"))
            isdir(dest_dir) && rm(dest_dir; recursive=true, force=true)
            mv(extracted, dest_dir; force=true)
            isdir(tmp_dir) && rm(tmp_dir; recursive=true, force=true)
            isfile(tmp_tar) && rm(tmp_tar; force=true)
            return dest_dir
        catch err
            last_err = err
            isfile(tmp_tar) && rm(tmp_tar; force=true)
            isdir(tmp_dir) && rm(tmp_dir; recursive=true, force=true)
        end
    end
    throw(LibraryError("LURA-LIB-001", "无法下载 Ai4Energy ESML 社区标准库 $(archive)：$(last_err)"))
end

end # module Library

# 顶层多重分发方法扩展：check / run / to_esml / to_xml / to_esmlx

function check(
    comp::LibraryComponent;
    verify_runtime::Bool=true,
    expected_sha256::Union{Nothing,AbstractString}=nothing,
)::Dict{String,Any}
    if comp.is_encrypted || comp.document === nothing
        throw(LibraryError("LURA-LIB-003", "加密模型包（.esmlx）需商业求解内核在内存中解密直算，不支持本地明文校验。"))
    end
    verify_runtime && Library.verify_runtime_sha256(; expected_sha256=expected_sha256)
    return ffi_check(comp.document.source)
end

function Base.run(
    comp::LibraryComponent;
    task::Union{Nothing,AbstractString,Symbol}=nothing,
    backend::Union{Symbol,AbstractString}=:auto,
    host::Union{Nothing,AbstractString}=nothing,
    api_key::Union{Nothing,AbstractString}=nothing,
    timeout::Real=60.0,
    verify_runtime::Bool=true,
    expected_sha256::Union{Nothing,AbstractString}=nothing,
    transport::Union{Nothing,Function}=nothing,
)::Dict{String,Any}
    return Library.run_component(
        comp;
        task=task,
        backend=backend,
        host=host,
        api_key=api_key,
        timeout=timeout,
        verify_runtime=verify_runtime,
        expected_sha256=expected_sha256,
        transport=transport,
    )
end

function to_esml(comp::LibraryComponent)::String
    (comp.is_encrypted || comp.document === nothing) &&
        throw(LibraryError("LURA-LIB-003", "加密模型包（.esmlx）不提供客户端明文导出，请联系 mingtao@xjtu.edu.cn。"))
    return ffi_fmt(comp.document.source; to_xml=false)
end

function to_xml(comp::LibraryComponent)::String
    (comp.is_encrypted || comp.document === nothing) &&
        throw(LibraryError("LURA-LIB-003", "加密模型包（.esmlx）不提供客户端明文 XML 导出，请联系 mingtao@xjtu.edu.cn。"))
    return ffi_fmt(comp.document.source; to_xml=true)
end

function to_esmlx(comp::LibraryComponent; public_key=nothing, recipient_key=nothing, expires=nothing)
    _ = (comp, public_key, recipient_key, expires)
    throw(LibraryError(
        "LURA-LIB-003",
        ".esmlx 加密模型封装与纯内存解密直算仅面向 Ai4Energy 商业版及旗舰求解内核提供。详情请参阅 RUNTIME_LICENSE.md 或联系 mingtao@xjtu.edu.cn。"
    ))
end
