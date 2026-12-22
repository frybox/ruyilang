#!/usr/bin/env bash
set -eu
compiler=$(realpath "$1")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
cat > control.ruyi <<'RUYI'

  (import std.math)
  (fn choose ((x i32)) i32
    (var a i32 0)
    (set a (if (> x 5) 8 9))
    a)
  (fn lazy ((take bool)) i32
    (if take (/ 1 0) (if true 7 (% 1 0))))
  (fn optional ((take bool)) (result i32)
    (ok (if take (try (err .Invalid)) 7)))
  (fn quotient ((a i8) (b i8)) i8 (/ a b))
  (fn residue ((a i8) (b i8)) i8 (% a b))
  (fn fdiv ((a f64) (b f64)) f64 (/ a b))
  (fn inclusive ((x i32) (y i32)) bool (if (<= x y) (>= x y) false))
  (fn flow () i32
    (var acc i32 0)
    (for x (array_of i32 1 2 3)
      (block
        (let y i32 (std.math.square_i32 x))
        (if (= x 2)
          (block (let v i32 7) (set acc (+ acc v)))
          (block (let v i32 y) (set acc (+ acc v))))))
    (while (< acc 20)
      (block (let delta i32 1) (set acc (+ acc delta))))
    acc)
  (fn start () i32
    (if (= (choose 6) 8) () (return 1))
    (if (= (choose 5) 9) () (return 2))
    (if (= (lazy false) 7) () (return 3))
    (match (optional true)
      (ok x (return 4))
      (err e (if (= e .Invalid) () (return 5))))
    (if (= (flow) 20) () (return 6))
    (if (= (quotient -7 3) -2) () (return 7))
    (if (= (residue -7 -3) 2) () (return 8))
    (if (= (residue -128 -1) 0) () (return 9))
    (if (inclusive -2 -2) () (return 10))
    (if (<= (int u8 2) 1) (return 11))
    (if (>= (int i32 -5) -4) (return 12))
    (let nan f32 (/ (float f32 0) (float f32 0)))
    (if (<= nan nan) (return 13))
    (if (>= nan nan) (return 14))
    (if (>= (float f64 0) (float f64 -0)) () (return 15))
    0)
RUYI
"$compiler" compile control.ruyi
"$compiler" run control.ruyi
"$compiler" run control.rbc
for body in '(add 1 2)' '(if (<= true false) 1 0)' '(if (>= (int i32 0) (int u32 0)) 1 0)' '(if true 8)' '(if true 8 false)' '(if true 8 (block false))' '(if true (block (let x i32 8))) x' '(if true (block (return 1)))' '(% (float f32 2) (float f32 1))' '(block (let x i32 1))'; do
    printf '(fn f () i32 %s)\n' "$body" > bad.ruyi
    if "$compiler" verify bad.ruyi 2>err; then echo "unexpected acceptance: $body" >&2; exit 1; fi
done
for expr in '(/ 1 0)' '(% 1 0)' '(/ -2147483648 -1)'; do
    printf '(fn f () i32 %s)\n' "$expr" > trap.ruyi
    "$compiler" compile trap.ruyi
    if "$compiler" run trap.rbc --entry f 2>err; then exit 1; fi
    test -s err
done

# 前向声明允许相互调用，也允许在定义之前作为函数值使用。
cat > forward.ruyi <<'RUYI'

  (decl is_even ((n i32)) bool)
  (fn is_odd ((n i32)) bool (if (= n 0) false (is_even (- n 1))))
  (fn apply ((f (fn (i32) bool)) (n i32)) bool (f n))
  (fn check ((n i32)) bool (apply is_even n))
  (fn is_even ((n i32)) bool (if (= n 0) true (is_odd (- n 1))))
  (fn start () i32
    (if (is_even (int i32 10)) () (return 1))
    (if (check (int i32 8)) 0 2))
RUYI
"$compiler" compile forward.ruyi -o forward.rbc
"$compiler" run forward.ruyi
"$compiler" run forward.rbc
cat > missing-decl.ruyi <<'RUYI'

  (decl pending () i32)
  (fn start () i32 0)
RUYI
if "$compiler" verify missing-decl.ruyi 2>err; then echo "unexpected acceptance: missing decl definition" >&2; exit 1; fi
grep -q "has no definition" err
cat > mismatch-decl.ruyi <<'RUYI'

  (decl value () i32)
  (fn value () i64 0)
  (fn start () i32 0)
RUYI
if "$compiler" verify mismatch-decl.ruyi 2>err; then echo "unexpected acceptance: mismatched decl" >&2; exit 1; fi
grep -q "does not match its forward declaration" err

# 类型方法在类型外定义，支持 UFCS、显式调用、函数值和前向声明互调。
cat > methods.ruyi <<'RUYI'
(type Point (record (x i32) (y i32)))
(decl Point.is_even ((self Point)) bool)
(fn Point.sum ((self Point)) i32
  (+ (field self x) (field self y)))
(fn Point.moved ((self Point) (dx i32)) Point
  (record_of ((x i32 (+ (field self x) dx)) (y i32 (field self y)))))
(fn Point.is_odd ((self Point)) bool
  (if (= (field self x) 0) false
    (Point.is_even (Point.moved self -1))))
(fn Point.is_even ((self Point)) bool
  (if (= (field self x) 0) true
    (Point.is_odd (Point.moved self -1))))
(fn apply ((f (fn (Point) i32)) (p Point)) i32 (f p))
(fn start () i32
  (let p Point (record_of ((x i32 2) (y i32 3))))
  (if (= (p.sum) 5) () (return 1))
  (if (= (Point.sum p) 5) () (return 2))
  (if (= (apply Point.sum p) 5) () (return 3))
  (if (Point.is_even p) 0 4))
RUYI
"$compiler" compile methods.ruyi -o methods.rbc
"$compiler" run methods.ruyi
"$compiler" run methods.rbc
cat > duplicate-method.ruyi <<'RUYI'
(type A (record (x i32)))
(type B (record (x i32)))
(fn A.f ((self A)) i32 1)
(fn B.f ((self B)) i32 2)
(fn start () i32 0)
RUYI
if "$compiler" verify duplicate-method.ruyi 2>err; then echo "unexpected acceptance: duplicate method" >&2; exit 1; fi
grep -q "duplicate method" err
