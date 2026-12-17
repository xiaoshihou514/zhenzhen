#lang racket/base
;; 把分镜程序变成命令行工具：在 .rkt 末尾写 (module+ main (storyboard-main 分镜))，
;; 然后 racket 片子.rkt 子命令 …（远程：scripts/remote run 片子.rkt 子命令 …）。
(require racket/match
         racket/string
         json
         "dsl.rkt"
         "zz.rkt")

(provide storyboard-main)

(define usage #<<EOF
用法：racket 片子.rkt [子命令]
  （不写）                       把分镜 JSON 写到标准输出
  json 文件                      把分镜 JSON 写进文件
  validate                       校验分镜（zz validate）
  check-speech                   逐句检查播音稿，列出有问题的句子
  preview 画面编号… [--out 目录] [--full]
                                 预览画面，每步一张 PNG（--full 出 1920×1080）
  render 目录 [--draft] [--backend local|command|external|draft] [--stop-after speech|frames]
         [--sources-dir 目录]    出片（--draft 为草稿：草稿配音、640×360）。command 的命令写在配置
                                 speech.command 里；external 时列出缺的句子（pending），交回见 import-speech
  evidence [--sources-dir 目录]  查整部分镜的出处
  sheet 目录 [--scenes s01,s05]  联络表：render 出片目录里每个画面每一步一张缩略图（zz sheet）
EOF
  )

;; 分出位置参数与 --选项（--draft、--full 不带值，其余带一个值）。
(define (split-flags args)
  (let loop ([args args] [pos '()] [flags (hasheq)])
    (match args
      ['() (values (reverse pos) flags)]
      [(cons (and f (or "--draft" "--full")) rest)
       (loop rest pos (hash-set flags (string->symbol (substring f 2)) #t))]
      [(list* (regexp #rx"^--(.+)$" (list _ name)) value rest)
       (loop rest pos (hash-set flags (string->symbol name) value))]
      [(list (regexp #rx"^--")) (raise-user-error (format "选项 ~a 缺少值\n~a" (car args) usage))]
      [(cons a rest) (loop rest (cons a pos) flags)])))

(define (show r) (write-json r #:indent 2) (newline))

(define (as-text x) (if (string? x) x (jsexpr->string x)))

(define (report-lines rs)
  (for ([r (in-list rs)])
    (define ps (hash-ref r 'problems '()))
    (define ws (hash-ref r 'warnings '()))
    (unless (and (null? ps) (null? ws))
      (printf "~a 第~a句：~a\n" (hash-ref r 'scene) (hash-ref r 'line) (hash-ref r 'text))
      (for ([p (in-list ps)]) (printf "  问题：~a\n" (as-text p)))
      (for ([w (in-list ws)]) (printf "  提醒：~a\n" (as-text w)))))
  (define bad (filter (λ (r) (not (eq? (hash-ref r 'passed #f) #t))) rs))
  (define secs (for/sum ([r (in-list rs)]) (let ([s (hash-ref r 'seconds 0)]) (if (real? s) s 0))))
  (printf "共 ~a 句，~a 句没通过；配音约 ~a 秒\n"
          (length rs) (length bad) (real->decimal-string secs 1))
  (unless (null? bad) (exit 1)))

;; 按命令行参数处理分镜。zz 报错时把问题清单写到标准错误，退出码 1。
(define (storyboard-main sb #:args [args (vector->list (current-command-line-arguments))])
  (define-values (pos flags) (split-flags args))
  (define (flag k) (hash-ref flags k #f))
  (with-handlers ([exn:fail:zhenzhen? (λ (e) (eprintf "~a\n" (exn-message e)) (exit 1))])
    (match pos
      ['() (write-storyboard sb)]
      [(list "json" file) (write-storyboard sb file) (eprintf "已写出 ~a\n" file)]
      [(list "validate") (show (validate sb))]
      [(list "check-speech") (report-lines (check-lines sb))]
      [(list "preview" ids ..1)
       (for ([id (in-list ids)])
         (show (preview id #:storyboard sb #:full (flag 'full)
                        #:out (and (flag 'out) (path->string (build-path (flag 'out) id))))))]
      [(list "render" out)
       (show (render sb #:out out #:draft (flag 'draft) #:backend (flag 'backend)
                     #:stop-after (flag 'stop-after) #:sources-dir (flag 'sources-dir)))]
      [(list "evidence") (show (evidence #:storyboard sb #:sources-dir (flag 'sources-dir)))]
      [(list "sheet" out)
       (show (sheet out #:scenes (and (flag 'scenes) (string-split (flag 'scenes) ","))))]
      [_ (eprintf "~a\n" usage) (exit 2)])))
