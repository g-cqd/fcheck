; id: isSupportedBitWidth
; claim: formal contract and trap-freedom proof for SpecType.isSupportedBitWidth(_:)
; expect: sat unsat unsat
(set-logic QF_BV)
(declare-const |bits| (_ BitVec 64))

; obligation: isSupportedBitWidth_non_vacuity (preconditions of `SpecType.isSupportedBitWidth(_:)` are satisfiable (non-vacuous))
(push)
(assert true)
(check-sat)
(pop)

; obligation: isSupportedBitWidth_ensures_1 (postcondition `implies(result, bits >= 8 && bits <= 64)` holds on all exit paths)
(push)
(assert (and true (not (=> (or (or (or (= |bits| (_ bv8 64)) (= |bits| (_ bv16 64))) (= |bits| (_ bv32 64))) (= |bits| (_ bv64 64))) (and (bvsge |bits| (_ bv8 64)) (bvsle |bits| (_ bv64 64)))))))
(check-sat)
(pop)

; obligation: isSupportedBitWidth_ensures_2 (postcondition `implies(result, bits == 8 || bits == 16 || bits == 32 || bits == 64)` holds on all exit paths)
(push)
(assert (and true (not (=> (or (or (or (= |bits| (_ bv8 64)) (= |bits| (_ bv16 64))) (= |bits| (_ bv32 64))) (= |bits| (_ bv64 64))) (or (or (or (= |bits| (_ bv8 64)) (= |bits| (_ bv16 64))) (= |bits| (_ bv32 64))) (= |bits| (_ bv64 64)))))))
(check-sat)
(pop)
