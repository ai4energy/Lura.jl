module LuraLinearAlgebraExt

using Lura
using LinearAlgebra

# 标量与符号节点内积支持：使 dot(c, P)、dot(P, c)、dot(P, P) 等纯正 Julia 写法开箱即用
LinearAlgebra.dot(a::Lura.AbstractLuraNode, b::Lura.AbstractLuraNode) = a * b
LinearAlgebra.dot(a::Real, b::Lura.AbstractLuraNode) = a * b
LinearAlgebra.dot(a::Lura.AbstractLuraNode, b::Real) = a * b

# 矩阵-向量 / 矩阵-矩阵乘法结果元素类型推导：零方法歧义兼容 Matrix / Diagonal / Symmetric / Transpose / Adjoint 及 Union{}
Base.promote_op(::typeof(LinearAlgebra.matprod), ::Type{<:Real}, ::Type{<:Lura.AbstractLuraNode}) = Lura.AbstractLuraNode
Base.promote_op(::typeof(LinearAlgebra.matprod), ::Type{<:Lura.AbstractLuraNode}, ::Type{<:Real}) = Lura.AbstractLuraNode
Base.promote_op(::typeof(LinearAlgebra.matprod), ::Type{<:Lura.AbstractLuraNode}, ::Type{<:Lura.AbstractLuraNode}) = Lura.AbstractLuraNode
Base.promote_op(::typeof(LinearAlgebra.matprod), ::Type{Union{}}, ::Type{Union{}}) = Union{}
Base.promote_op(::typeof(LinearAlgebra.matprod), ::Type{Union{}}, ::Type{<:Lura.AbstractLuraNode}) = Union{}
Base.promote_op(::typeof(LinearAlgebra.matprod), ::Type{<:Lura.AbstractLuraNode}, ::Type{Union{}}) = Union{}

end # module LuraLinearAlgebraExt
