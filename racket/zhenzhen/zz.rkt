#lang racket/base
;; 调用 zz。每个命令都是“JSON 进、JSON 出”（docs/设计.md 第 3 节）：请求写进标准输入，结果从标准
;; 输出读回；zz 的进度与日志（标准错误）原样转到 (current-error-port)。
;;
;; 结果 ok 不为真时抛 exn:fail:zhenzhen（problems 是中文问题清单，result 是完整结果）；
;; 每个函数都可以加 #:raise? #f，改为直接返回结果。
(require racket/port
         racket/file
         racket/string
         racket/runtime-path
         json
         "dsl.rkt"
         "util.rkt")

(provide zz zz-executable current-zz-config
         (struct-out exn:fail:zhenzhen)
         catalog catalog-markdown tool-schema
         validate check-speech check-lines reading numbers locate find-images make-chart
         preview speak health render check-video evidence import-speech sheet)

;; command：命令名；problems：问题清单（字符串）；result：zz 的完整结果（没有时为 #f）。
(struct exn:fail:zhenzhen exn:fail (command problems result) #:transparent)

;; 每个请求都带上的配置覆盖（散列表，见 docs/设计.md 第 7 节）；#f 表示不带。
(define current-zz-config (make-parameter #f))

(define-runtime-path repo-zz "../../zig-out/bin/zz")

(define (not-found why)
  (raise (exn:fail:zhenzhen (format "找不到 zz：~a" why) (current-continuation-marks) #f (list why) #f)))

;; 找 zz：环境变量 ZZ，其次 PATH，最后是仓库里编译出的 zig-out/bin/zz。
(define (zz-executable)
  (define env (getenv "ZZ"))
  (cond
    [(and env (not (string=? env "")))
     (define p (if (regexp-match? #rx"/" env)
                   (string->path env)
                   (or (find-executable-path env) (string->path env))))
     (unless (file-exists? p) (not-found (format "环境变量 ZZ 指向的 ~a 不存在" env)))
     p]
    [(find-executable-path "zz") => values]
    [(file-exists? repo-zz) (simplify-path repo-zz)]
    [else (not-found "PATH 里没有 zz，仓库里也还没有 zig-out/bin/zz（先在远程 scripts/remote build）")]))

;; 把标准错误转出去，同时留下最后 2000 字节，用于报错。
(define (relay from to tail)
  (define buf (make-bytes 4096))
  (let loop ()
    (define n (read-bytes-avail! buf from))
    (unless (eof-object? n)
      (write-bytes buf to 0 n)
      (flush-output to)
      (define t (bytes-append (unbox tail) (subbytes buf 0 n)))
      (set-box! tail (if (> (bytes-length t) 2000) (subbytes t (- (bytes-length t) 2000)) t))
      (loop))))

(define (as-text x) (if (string? x) x (jsexpr->string x)))

(define (result-problems r)
  (define ps (hash-ref r 'problems '()))
  (if (list? ps) (map as-text ps) (list (as-text ps))))

(define (failure-message cmd r)
  (define ps (result-problems r))
  (define stage (hash-ref r 'stage #f))
  (define sugg (hash-ref r 'suggestions #f))
  (string-append
   (format "zz ~a 没有通过" cmd)
   (if (null? ps) "（没有给出原因）" (format "（~a 个问题）：" (length ps)))
   (string-append* (for/list ([p (in-list ps)] [i (in-naturals 1)]) (format "\n  ~a. ~a" i p)))
   (if stage (format "\n  停在：~a（已完成的部分都保留了，原样重跑会接着做）" (as-text stage)) "")
   (if (and (list? sugg) (pair? sugg))
       (format "\n  相近的有：~a"
               (string-join (for/list ([s (in-list sugg)])
                              (if (hash? s) (as-text (hash-ref s 'name s)) (as-text s)))
                            "、"))
       "")))

;; (zz 命令 请求) → 结果（jsexpr）。请求里的符号、路径、素材值会先转成 JSON（见 ->jsexpr）。
;; 配置覆盖逐键合并（与 zz 合并配置文件的规则相同：对象逐键，其余整个替换）。
(define (merge-config a b)
  (cond
    [(not a) b]
    [(not b) a]
    [(and (hash? a) (hash? b))
     (for/fold ([h a]) ([(k v) (in-hash b)])
       (hash-set h k (if (hash? (hash-ref h k #f)) (merge-config (hash-ref h k) v) v)))]
    [else b]))

;; #:config 是只给这一次的配置覆盖，合并在 current-zz-config 之上。
(define (zz command [request (hasheq)] #:raise? [raise? #t] #:config [extra #f])
  (define cmd (if (symbol? command) (symbol->string command) command))
  (define req
    (let ([r (->jsexpr request)]
          [c (merge-config (and (current-zz-config) (->jsexpr (current-zz-config)))
                           (and extra (->jsexpr extra)))])
      (if c (hash-set r 'config c) r)))
  (define exe (zz-executable))
  (define err-to (current-error-port))
  (define-values (sp out in err)
    (with-handlers ([exn:fail? (λ (e)
                                 (raise (exn:fail:zhenzhen (format "启动 zz 失败：~a" (exn-message e))
                                                           (current-continuation-marks)
                                                           cmd (list (exn-message e)) #f)))])
      (subprocess #f #f #f exe cmd)))
  (define tail (box #""))
  (define relay-thread (thread (λ () (relay err err-to tail))))
  (define feed-thread
    (thread (λ ()
              (with-handlers ([exn:fail? void]) (write-json req in))
              (close-output-port in))))
  (define bs (port->bytes out))
  (close-input-port out)
  (subprocess-wait sp)
  (thread-wait feed-thread)
  (thread-wait relay-thread)
  (close-input-port err)
  (define code (subprocess-status sp))
  (define parsed (with-handlers ([exn:fail? (λ (_) #f)]) (bytes->jsexpr bs)))
  (define result
    (if (hash? parsed)
        parsed
        (let ([t (string-trim (bytes->string/utf-8 (unbox tail) #\?))])
          (hasheq 'ok #f
                  'problems (list (format "zz ~a 没有返回 JSON 结果（退出码 ~a）~a" cmd code
                                          (if (string=? t "") "" (string-append "；标准错误的最后几行：\n" t))))))))
  (finish cmd result raise?))

;; ok 不为真且 raise? 时抛错，否则原样返回。
(define (finish cmd result raise?)
  (if (and raise? (not (eq? (hash-ref result 'ok #f) #t)))
      (raise (exn:fail:zhenzhen (failure-message cmd result) (current-continuation-marks)
                                cmd (result-problems result) result))
      result))

;; ───────────────────────────── 配音后端 ─────────────────────────────
;;
;; speak、health、render 的 #:backend 可以是：
;;   'local（默认，在运行 zz 的机器上起工作进程）、'draft、'command、'external，或同名字符串；
;;   命令（字符串或路径的列表）：按 command 后端起这条命令，它要讲 worker/run.sh 的协议
;;     （docs/设计.md 4.2）。ssh 到实验室 GPU 之类写在命令里，例见 examples/speech-ssh.sh；
;;   函数 (λ (请求) …)：自己合成。zz 列出缺的句子，逐句调用这个函数，交回 zz 校验、进缓存，再接着做。
;;     请求是散列表：id、text（配音文字，可能带拼音标注 [行](hang2)）、plain（去掉标注）、voice（音色）、
;;     role（角色）、speed（语速系数）、seed。返回音频文件路径（WAV 最好，ffmpeg 读得了的都行）、
;;     WAV 字节，或 (hasheq 'file 路径 'chars 逐字时间戳)；逐字时间戳是 (hasheq 'start 秒 'end 秒) 的
;;     列表，与 text（或 plain）的非空白字符一一对应，没有就不给（字幕按字数分配时间）。

(define (backend-name b)
  (cond [(procedure? b) "external"]
        [(list? b) "command"]
        [else b]))

(define (backend-config b)
  (and (list? b)
       (hasheq 'speech (hasheq 'command (for/list ([x (in-list b)])
                                          (if (path? x) (path->string x) x))))))

;; 调用方函数合成 pending 里的句子，交给 import-speech。函数中途出错时，先把已合成的交回再抛出。
(define (supply-speech fn pending)
  (define temps '())
  (define (one p)
    (define got (fn p))
    (define-values (file chars)
      (cond
        [(bytes? got)
         (define f (make-temporary-file "zz-speech-~a.wav"))
         (call-with-output-file f (λ (o) (write-bytes got o)) #:exists 'truncate)
         (set! temps (cons f temps))
         (values f #f)]
        [(path-string? got) (values got #f)]
        [(and (hash? got) (path-string? (hash-ref got 'file #f)))
         (values (hash-ref got 'file) (hash-ref got 'chars #f))]
        [else (fail '配音函数 "应当返回音频文件路径、WAV 字节或 (hasheq 'file 路径 'chars …)，实际是 ~e" got)]))
    (put (hash-set p 'file (path->string (path->complete-path file))) 'chars chars))
  (define done '())
  (define (hand-in)
    (unless (null? done)
      (zz 'import-speech (hasheq 'items (reverse done)))))
  (dynamic-wind
   void
   (λ ()
     (with-handlers ([(λ (_) #t) (λ (e) (hand-in) (raise e))])
       (for ([p (in-list pending)]) (set! done (cons (one p) done))))
     (hand-in))
   (λ () (for ([f (in-list temps)]) (with-handlers ([exn:fail? void]) (delete-file f))))))

;; 按 #:backend 调用 speak、health、render。函数后端时：结果里有 pending 就逐句合成、交回，再调一次
;; （出片调语速时会再缺一轮），至多三轮。
(define (call-with-backend cmd request backend raise?)
  (define req (put request 'backend (and backend (backend-name backend))))
  (define fn (and (procedure? backend) backend))
  (let loop ([round 1])
    (define r (zz cmd req #:config (backend-config backend) #:raise? #f))
    (define pending (hash-ref r 'pending '()))
    (if (and fn (pair? pending) (<= round 3))
        (begin (supply-speech fn pending) (loop (add1 round)))
        (finish cmd r raise?))))

;; 交回调用方合成的配音：items 的每项照 pending 的一项带回，另加 'file（音频文件），可加 'chars。
(define (import-speech items #:raise? [raise? #t])
  (zz 'import-speech (hasheq 'items items) #:raise? raise?))

;; ───────────────────────────── 分镜参数 ─────────────────────────────

;; 分镜值直接放进请求，root 默认是写分镜的 .rkt 所在目录，其次当前目录；分镜文件给绝对路径。
(define (storyboard-fields sb root)
  (cond
    [(hash? sb)
     (hasheq 'storyboard sb 'root (dir-string (or root (storyboard-root sb) (current-directory))))]
    [(path-string? sb)
     (put (hasheq 'storyboard (path->string (path->complete-path sb))) 'root (and root (dir-string root)))]
    [else (fail 'zz "分镜应当是 storyboard 的结果或分镜文件路径，实际是 ~e" sb)]))

(define (storyboard-dir sb)
  (cond [(hash? sb) (storyboard-root sb)]
        [(path-string? sb) (let-values ([(dir _n _d) (split-path (path->complete-path sb))]) dir)]
        [else #f]))

;; ───────────────────────────── 各命令 ─────────────────────────────

(define (catalog #:format [fmt 'json] #:include-disabled [all? #f] #:raise? [raise? #t])
  (zz 'catalog (put (hasheq 'format fmt) 'include_disabled all?) #:raise? raise?))

;; 模板目录的 Markdown 说明（给自己看，或放进提示词）。
(define (catalog-markdown #:include-disabled [all? #f])
  (hash-ref (catalog #:format 'markdown #:include-disabled all?) 'markdown))

;; 工具的 JSON 参数模式（zz schema）；不给 tool 时给全部。
(define (tool-schema [tool #f] #:raise? [raise? #t])
  (zz 'schema (put (hasheq) 'tool tool) #:raise? raise?))

(define (validate sb #:root [root #f] #:max-scene-seconds [max-scene #f] #:raise? [raise? #t])
  (zz 'validate (put (storyboard-fields sb root) 'max_scene_seconds max-scene) #:raise? raise?))

(define (check-speech text #:voice [voice 'anchor] #:raise? [raise? #t])
  (zz 'check-speech (hasheq 'text text 'voice voice) #:raise? raise?))

;; 逐句 check-speech（有 speech 的查 speech）。每项是 check-speech 的结果，另加 scene、line（从 1 起）、text。
(define (check-lines sb #:raise? [raise? #t])
  (define j (storyboard->jsexpr sb))
  (for*/list ([s (in-list (hash-ref j 'scenes '()))]
              [l+i (in-list (for/list ([l (in-list (hash-ref s 'lines '()))] [i (in-naturals 1)])
                              (cons l i)))])
    (define l (car l+i))
    (define r (check-speech (hash-ref l 'speech (λ () (hash-ref l 'text "")))
                            #:voice (hash-ref l 'voice "anchor") #:raise? raise?))
    (hash-set* r 'scene (hash-ref s 'id "") 'line (cdr l+i) 'text (hash-ref l 'text ""))))

(define (reading text #:raise? [raise? #t])
  (zz 'reading (hasheq 'text text) #:raise? raise?))

(define (numbers text #:raise? [raise? #t])
  (zz 'numbers (hasheq 'text text) #:raise? raise?))

(define (locate place #:raise? [raise? #t])
  (zz 'locate (hasheq 'place place) #:raise? raise?))

(define (find-images url #:dir [dir #f] #:media [media #f] #:date [date #f] #:max [n #f] #:raise? [raise? #t])
  (zz 'find-images (put (hasheq 'url url) 'dir dir 'media media 'date date 'max n) #:raise? raise?))

;; 结果的 id 写进画面（#:chart），asset 进分镜：(result->asset 结果) 得到素材值。
(define (make-chart #:type type #:title title #:unit [unit #f] #:source source #:points points
                    #:sources [sources #f] #:sources-dir [sources-dir #f] #:raise? [raise? #t])
  (zz 'make-chart
      (put (hasheq 'type type 'title title 'source source 'points points)
           'unit unit 'sources sources 'sources_dir sources-dir)
      #:raise? raise?))

;; 预览一个画面：x 是画面值（scene、story 等的结果），或画面编号加 #:storyboard。
;; 素材取自分镜、画面里引用的素材值与 #:assets（素材值的列表）。步数默认与画面相同；
;; #:full #t 出 1920×1080（默认 960×540）。
(define (preview x #:storyboard [sb #f] #:assets [extra '()] #:out [out #f] #:root [root #f]
                 #:steps [steps #f] #:full [full #f]
                 #:date [date #f] #:title [title #f] #:program [program #f] #:look [look #f]
                 #:raise? [raise? #t])
  (define j (and sb (storyboard->jsexpr sb)))
  (define-values (template data own scene-steps*)
    (cond
      [(scene? x) (values (scene-template x) (scene-data x) (scene-assets x) (scene-steps x))]
      [(and j (or (symbol? x) (string? x)))
       (define id (if (symbol? x) (symbol->string x) x))
       (define s (for/first ([s (in-list (hash-ref j 'scenes '()))]
                             #:when (equal? (hash-ref s 'id #f) id))
                   s))
       (unless s (fail 'preview "分镜里没有编号为“~a”的画面" id))
       (values (hash-ref s 'template) (hash-ref s 'data (hasheq)) '() (hash-ref s 'steps 1))]
      [else (fail 'preview "应当给画面值，或画面编号加 #:storyboard，实际是 ~e" x)]))
  (define assets
    (for/fold ([h (if j (hash-ref j 'assets (hasheq)) (hasheq))])
              ([a (in-list (append own (if (asset? extra) (list extra) extra)))])
      (hash-set h (string->symbol (asset-id a)) (asset-json a))))
  (zz 'preview
      (put (hasheq 'template template 'data data 'assets assets
                   'root (dir-string (or root (and sb (storyboard-dir sb)) (current-directory))))
           'date (or date (and j (hash-ref j 'date #f)))
           'title (or title (and j (hash-ref j 'title #f)))
           'program (or program (and j (hash-ref j 'program #f)))
           'look (let ([l (or look (and j (hash-ref j 'look #f)))]) (if (symbol? l) (symbol->string l) l))
           'steps (or steps scene-steps*) 'full full 'out out)
      #:raise? raise?))

;; 合成一句配音：voice 是角色（anchor、narrator、quote）或音色编号。
;; #:backend 见上面“配音后端”。
(define (speak text #:voice [voice 'anchor] #:speech [speech #f] #:speed [speed #f]
               #:backend [backend #f] #:raise? [raise? #t])
  (call-with-backend 'speak (put (hasheq 'text text 'voice voice) 'speech speech 'speed speed)
                     backend raise?))

;; 配音健康检查：起工作进程、加载模型、合成一句（不查缓存）。函数后端没有健康检查。
(define (health #:backend [backend #f] #:voice [voice #f] #:text [text #f] #:raise? [raise? #t])
  (call-with-backend 'health (put (hasheq) 'voice voice 'text text) backend raise?))

;; 出片。配音没有全部完成时抛错（结果里 stage 写明停在哪一步），已做的部分都保留，原样重跑即可。
(define (render sb #:out out #:draft [draft #f] #:backend [backend #f]
                #:sources [sources #f] #:sources-dir [sources-dir #f] #:stop-after [stop-after #f]
                #:root [root #f] #:raise? [raise? #t])
  (call-with-backend 'render
                     (put (storyboard-fields sb root)
                          'out out 'draft draft 'sources sources 'sources_dir sources-dir
                          'stop_after stop-after)
                     backend raise?))

;; 成片检查（zz check）。不给分镜时用出片时保存的 work/storyboard.json；草稿成片加 #:draft #t，
;; 配音是静音草稿时再加 #:silent #t（不查静音与响度）。
(define (check-video video #:storyboard [sb #f] #:srt [srt #f] #:timeline [timeline #f]
                     #:draft [draft #f] #:silent [silent #f] #:root [root #f] #:raise? [raise? #t])
  (zz 'check (put (if sb (storyboard-fields sb root) (hasheq))
                  'video video 'srt srt 'timeline timeline 'draft draft 'silent silent)
      #:raise? raise?))

;; 联络表（zz sheet）：出片目录 out 里的画面，每个画面每一步一张缩略图，标上画面编号、时间码与模板。
;; #:scenes 只出这几个画面（编号列表）；#:columns 每行几格（默认 5）；#:dest 放 PNG 的目录
;; （默认 out/work/sheet/…）。结果的 pages 是各页 PNG 的路径，一页最多 30 格。
(define (sheet out #:scenes [scenes #f] #:columns [columns #f] #:dest [dest #f] #:raise? [raise? #t])
  (zz 'sheet (put (hasheq 'out out) 'scenes scenes 'columns columns 'dest dest) #:raise? raise?))

;; 出处检查：#:items 检查项列表，或 #:storyboard 查整部分镜，或 #:related 一句话找最相关的
;; #:k 段原文（#:refs 限定在哪几份原文里找）。原文来自 #:sources 或 #:sources-dir。
(define (evidence #:items [items #f] #:storyboard [sb #f] #:related [related #f] #:k [k #f]
                  #:refs [refs #f] #:sources [sources #f] #:sources-dir [sources-dir #f]
                  #:root [root #f] #:raise? [raise? #t])
  (zz 'evidence
      (put (if sb (storyboard-fields sb root) (hasheq))
           'items items 'related related 'k k 'refs refs 'sources sources 'sources_dir sources-dir)
      #:raise? raise?))

;; ───────────────────────────── 测试 ─────────────────────────────

(module+ test
  (require rackunit racket/file)

  ;; 假的 zz：回显命令与请求；fail、render、usage 模拟三种失败。
  (define stub-script #<<EOF
#!/bin/sh
req=$(cat)
echo "zz $1：进行中" >&2
case "$1" in
  fail) printf '{"ok":false,"problems":["scenes[0].data.title：最多 14 字","第二个问题"]}\n'; exit 1 ;;
  render) printf '{"ok":false,"stage":"speech","problems":["配音没有全部完成"],"request":%s}\n' "$req"; exit 1 ;;
  speak)
    case "$req" in
      *external*)
        if [ ! -e "$ZZ_STUB_STATE" ]; then
          : > "$ZZ_STUB_STATE"
          printf '{"ok":false,"problems":["还有 1 句等调用方配音"],"pending":[{"id":"speak","text":"[行](hang2)长","plain":"行长","voice":"zf_001","role":"anchor","speed":1.1,"seed":1234}]}\n'
          exit 1
        fi ;;
    esac
    printf '{"ok":true,"command":"speak","request":%s}\n' "$req" ;;
  import-speech) printf '%s' "$req" > "$ZZ_STUB_STATE.import"; printf '{"ok":true,"imported":[]}\n' ;;
  locate) printf '{"ok":false,"problems":["地名库里查不到“东経”"],"suggestions":[{"name":"东京"},"东莞"]}\n'; exit 1 ;;
  usage) echo "不认识的命令：usage" >&2; exit 2 ;;
  check-speech) printf '{"ok":true,"passed":true,"seconds":1.5,"problems":[],"warnings":[],"request":%s}\n' "$req" ;;
  *) printf '{"ok":true,"command":"%s","request":%s}\n' "$1" "$req" ;;
esac
EOF
    )
  (define dir (make-temporary-file "zz-stub-~a" 'directory))
  (define stub (build-path dir "zz"))
  (call-with-output-file stub (λ (o) (display stub-script o)))
  (file-or-directory-permissions stub #o755)
  (define old-zz (getenv "ZZ"))
  (void (putenv "ZZ" (path->string stub)))
  (define state (build-path dir "state"))
  (void (putenv "ZZ_STUB_STATE" (path->string state)))

  (define (quiet thunk)
    (parameterize ([current-error-port (open-output-string)]) (thunk)))

  (test-case "请求与结果；标准错误原样转出"
    (define err (open-output-string))
    (define r (parameterize ([current-error-port err]) (reading "15日")))
    (check-equal? (hash-ref r 'command) "reading")
    (check-equal? (hash-ref r 'request) (hasheq 'text "15日"))
    (check-regexp-match #rx"zz reading：进行中" (get-output-string err)))

  (test-case "符号转字符串，#f 的字段不写，配置覆盖"
    (define r (quiet (λ () (parameterize ([current-zz-config (hash 'speech (hash 'backend 'draft))])
                             (speak "你好" #:voice 'quote)))))
    (check-equal? (hash-ref r 'request)
                  (hasheq 'text "你好" 'voice "quote" 'config (hasheq 'speech (hasheq 'backend "draft")))))

  (define img (image 'img-1 "a.jpg" #:credit "共同社"))
  (define sb (storyboard #:id "t" #:title "测试" #:date "2026-12-16"
               (opening #:program "x" (say "本节目由人工智能生成。") (say "第二句" #:speech "第二句话"))
               (story #:title "标题" #:image img (say "一。"))))

  (test-case "分镜值直接放进请求，root 是写分镜的文件所在目录"
    (define r (quiet (λ () (validate sb #:max-scene-seconds 20))))
    (define req (hash-ref r 'request))
    (check-equal? (hash-ref req 'storyboard) sb)
    (check-equal? (hash-ref req 'root) (dir-string (storyboard-root sb)))
    (check-equal? (hash-ref req 'max_scene_seconds) 20)
    (check-equal? (hash-ref (hash-ref (quiet (λ () (validate sb #:root "/srv/a/"))) 'request) 'root)
                  "/srv/a"))

  (test-case "分镜文件给绝对路径，不带 root"
    (define req (hash-ref (quiet (λ () (render "x/sb.json" #:out "out/t" #:draft #t #:raise? #f)))
                          'request))
    (check-equal? (hash-ref req 'storyboard) (path->string (path->complete-path "x/sb.json")))
    (check-false (hash-has-key? req 'root))
    (check-equal? (hash-ref req 'out) "out/t")
    (check-equal? (hash-ref req 'draft) #t))

  (test-case "预览：按编号取画面，素材来自分镜"
    (define req (hash-ref (quiet (λ () (preview 's02 #:storyboard sb #:out "out/p"))) 'request))
    (check-equal? (hash-ref req 'template) "story")
    (check-equal? (hash-ref req 'data) (hasheq 'title "标题" 'image "img-1"))
    (check-equal? (hash-ref req 'assets) (hash-ref sb 'assets))
    (check-equal? (hash-ref req 'date) "2026-12-16")
    (check-equal? (hash-ref req 'steps) 1)
    (check-false (hash-has-key? req 'look))
    (check-equal? (hash-ref (hash-ref (quiet (λ () (preview 's02 #:storyboard sb #:look 'diorama))) 'request)
                            'look)
                  "diorama")
    (check-equal? (hash-ref (hash-ref (quiet (λ () (preview 's02 #:storyboard sb #:steps 3))) 'request)
                            'steps)
                  3)
    (define req2 (hash-ref (quiet (λ () (preview (story #:title "单独" #:image img)))) 'request))
    (check-equal? (hash-keys (hash-ref req2 'assets)) '(img-1))
    (define req3 (hash-ref (quiet (λ () (preview (story #:title "两步" #:image img
                                                      (say "一") (step) (say "二")))))
                           'request))
    (check-equal? (hash-ref req3 'steps) 2))

  (test-case "联络表：出片目录与只出部分画面"
    (define req (hash-ref (quiet (λ () (sheet "out/x" #:scenes '(s01 s03)))) 'request))
    (check-equal? req (hasheq 'out "out/x" 'scenes '("s01" "s03"))))

  (test-case "逐句检查：有 speech 的查 speech"
    (define rs (quiet (λ () (check-lines sb))))
    (check-equal? (map (λ (r) (list (hash-ref r 'scene) (hash-ref r 'line))) rs)
                  '(("s01" 1) ("s01" 2) ("s02" 1)))
    (check-equal? (hash-ref (hash-ref (cadr rs) 'request) 'text) "第二句话"))

  (test-case "ok 为假：抛 exn:fail:zhenzhen，问题逐条列出"
    (define e (with-handlers ([exn:fail:zhenzhen? values]) (quiet (λ () (zz 'fail)))))
    (check-true (exn:fail:zhenzhen? e))
    (check-equal? (exn:fail:zhenzhen-command e) "fail")
    (check-equal? (length (exn:fail:zhenzhen-problems e)) 2)
    (check-regexp-match #rx"2 个问题.*\n  1\\. scenes\\[0\\]\\.data\\.title" (exn-message e))
    (check-equal? (hash-ref (quiet (λ () (zz 'fail #:raise? #f))) 'ok) #f))

  (test-case "函数后端：按 pending 调函数，交回 import-speech，再调一次"
    (define got #f)
    (define r (quiet (λ () (speak "行长" #:backend (λ (p) (set! got p) "/srv/a.wav")))))
    (check-equal? (hash-ref (hash-ref r 'request) 'backend) "external")
    (check-equal? (hash-ref got 'plain) "行长")
    (define items (hash-ref (with-input-from-file (path-add-extension state #".import") read-json) 'items))
    (check-equal? (map (λ (i) (list (hash-ref i 'id) (hash-ref i 'text) (hash-ref i 'file))) items)
                  '(("speak" "[行](hang2)长" "/srv/a.wav")))
    (delete-file state))

  (test-case "命令后端：命令写进配置覆盖，与 current-zz-config 合并"
    (define r (quiet (λ () (parameterize ([current-zz-config (hash 'speech (hash 'seed 7))])
                             (speak "你好" #:backend (list "/x/speech-ssh.sh" "host-a"))))))
    (define req (hash-ref r 'request))
    (check-equal? (hash-ref req 'backend) "command")
    (check-equal? (hash-ref req 'config)
                  (hasheq 'speech (hasheq 'seed 7 'command '("/x/speech-ssh.sh" "host-a")))))

  (test-case "出片停在配音：报出停在哪一步"
    (check-exn #rx"停在：speech" (λ () (quiet (λ () (render sb #:out "out/t"))))))

  (test-case "查不到地名：列出相近的"
    (check-exn #rx"相近的有：东京、东莞" (λ () (quiet (λ () (locate "东経"))))))

  (test-case "用法错误：没有 JSON，带上标准错误"
    (check-exn #rx"没有返回 JSON 结果（退出码 2）.*不认识的命令" (λ () (quiet (λ () (zz 'usage))))))

  (test-case "找不到 zz"
    (void (putenv "ZZ" (path->string (build-path dir "没有这个文件"))))
    (check-exn #rx"找不到 zz" (λ () (zz 'catalog)))
    (void (putenv "ZZ" (path->string stub))))

  (void (if old-zz
            (putenv "ZZ" old-zz)
            (environment-variables-set! (current-environment-variables) #"ZZ" #f)))
  (delete-directory/files dir))
