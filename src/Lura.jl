"""
    Lura

ESML v3.0.1 能源系统建模语言的原生 Julia 接口（零外部依赖，纯正多重分发）。
"""
module Lura

using Base64
using Downloads
using Libdl
using Printf
using SHA

export AbstractLuraNode,
    AbstractLuraExpr,
    LuraExpr,
    AbstractBackend,
    LocalBackend,
    RemoteBackend,
    Model,
    LuraParam,
    LuraVar,
    LuraAxisArray,
    LuraEq,
    LuraTask,
    SteadyTask,
    SimulateTask,
    OptimizeTask,
    SolveResult,
    CheckReport,
    ResidualEntry,
    ResidualTable,
    Param,
    ParamArray,
    Var,
    VarArray,
    axiskeys,
    Equation!,
    Objective!,
    add_task!,
    run_task!,
    set_value!,
    set_start!,
    set_bounds!,
    D,
    value,
    value_si,
    @parameters,
    @parameter,
    @variables,
    @variable,
    @expressions,
    @expression,
    @equations,
    @constraint,
    @constraints,
    @objective,
    @add_task,
    @tasks,
    to_esml,
    to_xml,
    to_esmlx,
    load_esml,
    load_xml,
    run_esml,
    install_runtime,
    runtime_filename,
    check,
    residuals,
    solve!,
    props,
    engine_version,
    abi_version,
    allowed_fluids,
    Library,
    LibraryComponent,
    LibraryError,
    EsmlDocument

include("json.jl")
include("units.jl")
include("ffi.jl")
include("types.jl")
include("props.jl")
include("codegen.jl")
include("backends.jl")
include("diagnostics.jl")
include("io.jl")
include("macros.jl")
include("display.jl")
include("library.jl")

end # module Lura
