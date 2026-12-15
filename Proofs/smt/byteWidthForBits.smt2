; id: byteWidthForBits
; claim: formal contract and trap-freedom proof for SpecType.byteWidthForBits(_:)
; expect: sat unsat unsat unsat unsat unsat
(set-logic QF_BV)
(declare-const |bits| (_ BitVec 64))

; obligation: byteWidthForBits_non_vacuity (preconditions of `SpecType.byteWidthForBits(_:)` are satisfiable (non-vacuous))
(push)
(assert (or (or (or (= |bits| (_ bv8 64)) (= |bits| (_ bv16 64))) (= |bits| (_ bv32 64))) (= |bits| (_ bv64 64))))
(check-sat)
(pop)

; obligation: byteWidthForBits_trap-freedom_1 (checked `/` has non-zero divisor and no MIN / -1 overflow)
(push)
(assert (and (or (or (or (= |bits| (_ bv8 64)) (= |bits| (_ bv16 64))) (= |bits| (_ bv32 64))) (= |bits| (_ bv64 64))) (not (and (not (= (_ bv8 64) (_ bv0 64))) (not (and (= |bits| #x8000000000000000) (= (_ bv8 64) (bvneg (_ bv1 64)))))))))
(check-sat)
(pop)

; obligation: byteWidthForBits_ensures_1 (postcondition `result >= 1` holds on all exit paths)
(push)
(assert (and (or (or (or (= |bits| (_ bv8 64)) (= |bits| (_ bv16 64))) (= |bits| (_ bv32 64))) (= |bits| (_ bv64 64))) (not (bvsge (bvsdiv |bits| (_ bv8 64)) (_ bv1 64)))))
(check-sat)
(pop)

; obligation: byteWidthForBits_ensures_2 (postcondition `result <= 8` holds on all exit paths)
(push)
(assert (and (or (or (or (= |bits| (_ bv8 64)) (= |bits| (_ bv16 64))) (= |bits| (_ bv32 64))) (= |bits| (_ bv64 64))) (not (bvsle (bvsdiv |bits| (_ bv8 64)) (_ bv8 64)))))
(check-sat)
(pop)

; obligation: byteWidthForBits_ensures_3 (postcondition `result * 8 == bits` holds on all exit paths)
(push)
(assert (and (or (or (or (= |bits| (_ bv8 64)) (= |bits| (_ bv16 64))) (= |bits| (_ bv32 64))) (= |bits| (_ bv64 64))) (not (= (bvmul (bvsdiv |bits| (_ bv8 64)) (_ bv8 64)) |bits|))))
(check-sat)
(pop)

; obligation: byteWidthForBits_trap-freedom_2 (checked `*` does not overflow)
(push)
(assert (and (or (or (or (= |bits| (_ bv8 64)) (= |bits| (_ bv16 64))) (= |bits| (_ bv32 64))) (= |bits| (_ bv64 64))) (not (= (bvmul ((_ sign_extend 64) (bvsdiv |bits| (_ bv8 64))) ((_ sign_extend 64) (_ bv8 64))) ((_ sign_extend 64) ((_ extract 63 0) (bvmul ((_ sign_extend 64) (bvsdiv |bits| (_ bv8 64))) ((_ sign_extend 64) (_ bv8 64)))))))))
(check-sat)
(pop)
