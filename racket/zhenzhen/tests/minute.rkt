#lang racket/base
;; examples/minute.rkt 拼出的分镜必须与手写的 examples/minute.json 结构相同。
(require rackunit
         racket/runtime-path
         racket/port
         racket/system
         json
         zhenzhen)

(define-runtime-path minute-rkt "../../../examples/minute.rkt")
(define-runtime-path minute-json "../../../examples/minute.json")
(define-runtime-path examples-dir "../../../examples/")

(define expected (call-with-input-file minute-json read-json))
(define minute (dynamic-require minute-rkt 'minute))

;; 不相等时逐个画面比，报错更好读。
(test-case "与 minute.json 相同"
  (for ([key (in-list '(version id title date program target pacing chapters assets))])
    (check-equal? (hash-ref minute key #f) (hash-ref expected key #f) (format "顶层字段 ~a" key)))
  (for ([got (in-list (hash-ref minute 'scenes))] [want (in-list (hash-ref expected 'scenes))])
    (check-equal? got want (format "画面 ~a" (hash-ref want 'id))))
  (check-equal? minute expected))

(test-case "素材根目录是 examples/"
  (check-equal? (simplify-path (storyboard-root minute)) (simplify-path examples-dir)))

(test-case "作为脚本运行时把同样的分镜写到标准输出"
  (define racket (find-executable-path "racket"))
  (when racket
    (define out (with-output-to-string
                  (λ () (check-true (system* racket (path->string minute-rkt))))))
    (check-equal? (string->jsexpr out) expected)))
