#lang racket/base
;; 端到端：函数后端（external）出片。配音函数用 ffmpeg 生成一段 22.05 kHz 的正弦音（时长按字数估），
;; 检查：zz 列出缺的句子 → 逐句调函数 → import-speech 交回（转成 24 kHz）→ 出片通过；第二次全部命中
;; 缓存、不再调函数。缓存放在输出目录里、模型名另起，不会混进正式配音的缓存。
;;
;;   racket scripts/e2e-external.rkt 输出目录        （scripts/e2e.sh 会调用）
(require racket/file
         racket/system
         json
         zhenzhen)

(define out (path->complete-path (vector-ref (current-command-line-arguments) 0)))
(define ffmpeg (or (find-executable-path "ffmpeg") (error 'e2e "找不到 ffmpeg")))

(define calls 0)
(define (tone req)
  (set! calls (add1 calls))
  (define secs (+ 0.4 (/ (string-length (hash-ref req 'plain)) 4.5 (hash-ref req 'speed))))
  (define f (make-temporary-file "zz-tone-~a.wav"))
  (unless (system* ffmpeg "-nostdin" "-v" "error" "-y" "-f" "lavfi"
                   "-i" (format "sine=frequency=330:duration=~a" (real->decimal-string secs 2))
                   "-ar" "22050" f)
    (error 'e2e "ffmpeg 生成正弦音失败"))
  (begin0 (file->bytes f) (delete-file f)))

(define (go)
  (parameterize ([current-zz-config
                  (hash 'speech (hash 'model "e2e-tone"
                                      'cache_dir (path->string (build-path out "speech-cache"))))])
    (render "examples/minute.json" #:out (path->string (build-path out "video")) #:draft #t
            #:backend tone #:sources-dir "examples/sources")))

(delete-directory/files out #:must-exist? #f)
(define first (go))
(define first-calls calls)
(define second (go))

(define bad '())
(define (need ok? msg) (unless ok? (set! bad (cons msg bad))))
(need (hash-ref first 'ok #f) "第一次出片失败")
(need (>= first-calls 13) (format "配音函数只调了 ~a 次（应当每句一次）" first-calls))
(need (= calls first-calls) (format "第二次又调了配音函数 ~a 次" (- calls first-calls)))
(define sp (hash-ref second 'speech))
(need (= (hash-ref sp 'cached) (hash-ref sp 'requested)) (format "第二次配音没有全部命中缓存：~a" (jsexpr->string sp)))
(need (hash-ref (hash-ref first 'check) 'passed #f) "成片检查不合格")
(for ([m (in-list (reverse bad))]) (printf "失败：~a\n" m))
(printf "函数后端：~a（配音函数调用 ~a 次，时长 ~a 秒）\n"
        (if (null? bad) "通过" (format "~a 项失败" (length bad))) first-calls (hash-ref first 'duration))
(exit (if (null? bad) 0 1))
