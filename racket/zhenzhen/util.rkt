#lang racket/base
;; 内部小件，不从 zhenzhen 导出。
(provide fail put dir-string)

;; 中文报错：“谁：说明”。
(define (fail who fmt . args)
  (raise (exn:fail:contract (format "~a：~a" who (apply format fmt args))
                            (current-continuation-marks))))

;; (put 表 键 值 …)：逐个加进不可变散列表，值为 #f 的不写。
(define (put h . kvs)
  (let loop ([h h] [kvs kvs])
    (if (null? kvs)
        h
        (loop (if (cadr kvs) (hash-set h (car kvs) (cadr kvs)) h) (cddr kvs)))))

;; 目录的绝对路径字符串，不带末尾的 /。
(define (dir-string p)
  (define s (path->string (simplify-path (path->complete-path p))))
  (if (and (> (string-length s) 1) (regexp-match? #rx"/$" s))
      (substring s 0 (sub1 (string-length s)))
      s))
