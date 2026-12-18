#lang racket/base
;; 分镜语言：用 Racket 拼出分镜脚本（格式见 docs/设计.md 与需求稿第 5 节，第 1 版）。
;;
;; 这里只负责“拼”。模板有哪些字段、多长、几步，一律由 zz validate 按模板目录（src/catalog.zig）
;; 检查；这里不重复声明任何字段（V1）。拼出来的是 jsexpr：键为符号的 hasheq、列表、字符串、数字。
;;
;; 约定：
;; - 画面的关键字参数里，#:id #:steps #:motion #:transition #:min-seconds #:priority #:item #:reserve 是画面
;;   选项，#:data 给一张现成的数据表，其余关键字都是 data 字段（#:foo-bar → "foo_bar"）；
;; - 关键字参数给 #f 等于不写这个字段；
;; - 值里的符号变字符串（'img-1 → "img-1"），素材值变它的编号，并自动收进分镜的 assets。
(require racket/list
         racket/string
         json
         (for-syntax racket/base)
         "util.rkt")

(provide storyboard storyboard* storyboard->jsexpr storyboard-root write-storyboard
         scene scene? scene-template scene-data scene-steps scene-assets
         say step chapter obj
         asset image map-asset chart-asset result->asset asset? asset-id asset-json
         ->jsexpr
         ;; 各模板的快捷写法（与模板同名；与 Racket 或本库冲突的加 -card）
         opening front-page teasers anchor segment story map-card figures quote-card chart
         timeline voices brief-list commentary chapter-card sources-card outro)

;; ───────────────────────────── 转成 JSON ─────────────────────────────

(define (kw->key kw)
  (string->symbol (string-replace (keyword->string kw) "-" "_")))

(define (->key k)
  (cond [(symbol? k) k]
        [(string? k) (string->symbol k)]
        [(keyword? k) (kw->key k)]
        [else (fail '分镜 "对象的键只能是符号、字符串或关键字，实际是 ~e" k)]))

(define (->id who x)
  (cond [(string? x) x]
        [(symbol? x) (symbol->string x)]
        [else (fail who "编号应当是符号或字符串，实际是 ~e" x)]))

;; 把 Racket 值转成 jsexpr。`found` 是一个盒子时，遇到的素材值收集进去。
(define (->jsexpr v [found #f])
  (let conv ([v v])
    (cond
      [(asset-value? v)
       (when found (set-box! found (cons v (unbox found))))
       (asset-value-id v)]
      [(or (string? v) (boolean? v) (exact-integer? v)) v]
      [(eq? v 'null) v] ; JSON 的 null 照旧
      [(symbol? v) (symbol->string v)]
      [(path? v) (path->string v)]
      [(and (real? v) (rational? v)) (exact->inexact v)]
      [(list? v) (map conv v)]
      [(vector? v) (for/list ([x (in-vector v)]) (conv x))]
      [(hash? v) (for/hasheq ([(k x) (in-hash v)]) (values (->key k) (conv x)))]
      [(scn? v) (fail '分镜 "画面（模板 ~a）不能放进数据字段里" (scn-template v))]
      [(line? v) (fail '分镜 "say 只能直接放在画面里，不能放进数据字段：~e" (line-text v))]
      [else (fail '分镜 "这个值写不成 JSON：~e" v)])))

;; 把嵌套列表摊平，去掉 #f 与 (void)，方便用 for/list、when 生成。
(define (flatten-items xs)
  (for*/list ([x (in-list xs)]
              [y (in-list (cond [(list? x) (flatten-items x)]
                                [(or (not x) (void? x)) '()]
                                [else (list x)]))])
    y))

;; ───────────────────────────── 素材 ─────────────────────────────

(struct asset-value (id json) #:transparent)

(define (asset? x) (asset-value? x))
(define (asset-id a) (asset-value-id a))
(define (asset-json a) (asset-value-json a))

;; 通用的素材：编号与内容（散列表，键为符号或字符串）。
(define (asset id json)
  (unless (hash? json) (fail 'asset "素材内容应当是散列表，实际是 ~e" json))
  (asset-value (->id 'asset id) (->jsexpr json)))

;; 图片。file 可以是路径，也可以是 find-images 结果里的一项（取其 file、url、width、height、credit）。
(define (image id file #:credit [credit #f] #:url [url #f] #:width [width #f] #:height [height #f])
  (define base
    (if (hash? file)
        (for*/hasheq ([k (in-list '(file url width height credit))]
                      [v (in-value (hash-ref file k #f))]
                      #:when v)
          (values k v))
        (hasheq 'file file)))
  (asset id (put (hash-set base 'kind "image") 'credit credit 'url url 'width width 'height height)))

;; 地图（map 模板未经人工比对前停用）。
(define (map-asset id #:view [view #f] #:highlight [highlight #f] #:pins [pins #f])
  (asset id (put (hasheq 'kind "map") 'view view 'highlight highlight 'pins pins)))

;; 手写的图表素材。一般用 make-chart（当场核对出处）再 result->asset。
(define (chart-asset id #:type [type #f] #:title [title #f] #:unit [unit #f]
                     #:source [source #f] #:points [points #f])
  (asset id (put (hasheq 'kind "chart") 'type type 'title title 'unit unit 'source source 'points points)))

;; make-chart 的结果 → 素材值。
(define (result->asset r)
  (unless (and (hash? r) (hash-ref r 'id #f) (hash? (hash-ref r 'asset #f)))
    (fail 'result->asset "应当传入 make-chart 的结果（含 id 与 asset），实际是 ~e" r))
  (asset (hash-ref r 'id) (hash-ref r 'asset)))

;; ───────────────────────────── 句子、步与章节 ─────────────────────────────

(struct line (voice text speech refs pause step))
(struct step-mark (n))
(struct chapter-mark (title))

;; 一句配音。text 是显示文字（字幕），数字写阿拉伯数字；speech 是配音文字，一般不写，由读法处理生成。
(define (say text #:voice [voice 'anchor] #:speech [speech #f] #:refs [refs '()]
             #:pause [pause #f] #:step [step #f])
  (unless (string? text) (fail 'say "配音句应当是字符串，实际是 ~e" text))
  (when (and step (not (exact-positive-integer? step)))
    (fail 'say "#:step 应当是正整数，实际是 ~e" step))
  (line voice text speech (cond [(not refs) '()] [(list? refs) refs] [else (list refs)]) pause step))

;; (step)：之后的句子进入下一步；(step n)：之后的句子进入第 n 步。
(define (step [n #f])
  (when (and n (not (exact-positive-integer? n)))
    (fail 'step "步号应当是正整数，实际是 ~e" n))
  (step-mark n))

;; 章节标记：从下一个画面开始。
(define (chapter title)
  (unless (string? title) (fail 'chapter "章节标题应当是字符串，实际是 ~e" title))
  (chapter-mark title))

;; 嵌套对象：(obj #:image small #:text "…")；值为 #f 的字段不写。
(define obj
  (procedure-rename
   (make-keyword-procedure
    (λ (kws vals . rest)
      (unless (null? rest)
        (fail 'obj "只接受关键字参数，例如 (obj #:text \"…\")；多出的位置参数：~e" rest))
      (for/hasheq ([k (in-list kws)] [v (in-list vals)] #:when v)
        (values (kw->key k) v))))
   'obj))

;; ───────────────────────────── 画面 ─────────────────────────────

;; options：画面选项（已转成 JSON，不含 id、steps）；steps：给定的或推出的步数；assets：数据里引用的素材值。
(struct scn (template id options data lines steps assets))

(define (scene? x) (scn? x))
(define (scene-template s) (scn-template s))
(define (scene-data s) (scn-data s))
(define (scene-steps s) (scn-steps s))
(define (scene-assets s) (scn-assets s))

(define option-keys
  (hasheq '#:id 'id '#:steps 'steps '#:motion 'motion '#:transition 'transition '#:min-seconds 'min_seconds
          '#:priority 'priority '#:item 'item '#:reserve 'reserve))

(define (build-scene who template kws vals items)
  (define tname (->id who template))
  (define-values (opts fields extra)
    (for/fold ([opts (hasheq)] [fields (hasheq)] [extra (hasheq)])
              ([k (in-list kws)] [v (in-list vals)])
      (cond
        [(eq? k '#:data)
         (unless (or (not v) (hash? v)) (fail who "#:data 应当是散列表，实际是 ~e" v))
         (values opts fields (or v (hasheq)))]
        [(hash-ref option-keys k #f) => (λ (key) (values (put opts key v) fields extra))]
        [else (values opts (put fields (kw->key k) v) extra)])))
  (define found (box '()))
  (define data
    (->jsexpr (for/fold ([h (for/hasheq ([(k v) (in-hash extra)]) (values (->key k) v))])
                        ([(k v) (in-hash fields)])
                (hash-set h k v))
              found))
  ;; 逐句定步：(step) 加一步，(step n) 或 #:step n 跳到第 n 步，其余沿用当前步。
  (define-values (marked highest)
    (for/fold ([acc '()] [cur 1] [hi 1] #:result (values (reverse acc) hi))
              ([x (in-list (flatten-items items))])
      (cond
        [(step-mark? x)
         (define n (or (step-mark-n x) (add1 cur)))
         (values acc n (max hi n))]
        [(line? x)
         (define n (or (line-step x) cur))
         (values (cons (cons n x) acc) n (max hi n))]
        [else
         (fail who "画面里只能放 say、step（或它们的列表）；数据字段要写成关键字，例如 #:title \"…\"。多出来的是：~e" x)])))
  (define lines
    (for/list ([p (in-list marked)] [prev (in-list (cons 1 (map car marked)))])
      (define n (car p))
      (define l (cdr p))
      (->jsexpr (put (hasheq 'voice (line-voice l) 'text (line-text l))
                     'speech (line-speech l)
                     'step (and (or (> n 1) (< n prev)) n)
                     'refs (and (pair? (line-refs l)) (line-refs l))
                     'pause (line-pause l)))))
  (define id (hash-ref opts 'id #f))
  (scn tname
       (and id (->id who id))
       (->jsexpr (hash-remove (hash-remove opts 'id) 'steps))
       data
       lines
       (hash-ref opts 'steps highest)
       (reverse (unbox found))))

;; 通用画面：(scene '模板名 #:字段 值 … 句子或步 …)。
(define scene
  (procedure-rename
   (make-keyword-procedure
    (λ (kws vals template . items) (build-scene 'scene template kws vals items)))
   'scene))

(define (template-scene name who)
  (procedure-rename
   (make-keyword-procedure
    (λ (kws vals . items) (build-scene who name kws vals items)))
   who))

(define-syntax-rule (define-shortcuts [id name] ...)
  (begin (define id (template-scene 'name 'id)) ...))

(define-shortcuts
  [opening opening] [front-page front-page] [teasers teasers] [anchor anchor] [segment segment] [story story]
  [map-card map] [figures figures] [quote-card quote] [chart chart] [timeline timeline]
  [voices voices] [brief-list brief-list] [commentary commentary] [chapter-card chapter]
  [sources-card sources] [outro outro])

(define (scene->jsexpr s id)
  (for/fold ([h (put (hasheq 'id id 'template (scn-template s) 'data (scn-data s) 'lines (scn-lines s))
                     'steps (and (not (equal? (scn-steps s) 1)) (scn-steps s)))])
            ([(k v) (in-hash (scn-options s))])
    (hash-set h k v)))

;; ───────────────────────────── 分镜 ─────────────────────────────

;; 分镜 → 源文件所在目录（素材相对路径的默认根）。
(define roots (make-weak-hasheq))

(define (auto-id n) (if (< n 10) (format "s0~a" n) (format "s~a" n)))

(define (storyboard* #:source-file [src #f]
                     #:id [id #f] #:title [title #f] #:date [date #f] #:program [program #f]
                     #:look [look #f]
                     #:target [target #f] #:tolerance [tolerance #f]
                     #:max-scene-seconds [max-scene #f]
                     #:voices [voices #f]
                     #:width [width #f] #:height [height #f] #:fps [fps #f]
                     #:root [root #f]
                     . items)
  (define assets (make-hash))
  (define (add-asset! a)
    (define old (hash-ref assets (asset-value-id a) #f))
    (cond [(not old) (hash-set! assets (asset-value-id a) (asset-value-json a))]
          [(not (equal? old (asset-value-json a)))
           (fail 'storyboard "素材编号“~a”有两份不同的内容" (asset-value-id a))]))
  (define-values (scenes chapters pending _count)
    (for/fold ([scenes '()] [chapters '()] [pending '()] [n 0])
              ([x (in-list (flatten-items items))])
      (cond
        [(asset-value? x) (add-asset! x) (values scenes chapters pending n)]
        [(chapter-mark? x) (values scenes chapters (cons (chapter-mark-title x) pending) n)]
        [(scn? x)
         (define sid (or (scn-id x) (auto-id (add1 n))))
         (for-each add-asset! (scn-assets x))
         (values (cons (scene->jsexpr x sid) scenes)
                 (for/fold ([cs chapters]) ([t (in-list (reverse pending))])
                   (cons (hasheq 'title t 'start sid) cs))
                 '()
                 (add1 n))]
        [(line? x) (fail 'storyboard "say 要放在画面里，不能直接放在分镜里：~e" (line-text x))]
        [else (fail 'storyboard "分镜里只能放素材、章节与画面（或它们的列表），多出来的是：~e" x)])))
  (unless (null? pending)
    (fail 'storyboard "章节“~a”后面没有画面" (last pending)))
  (define sb
    (->jsexpr
     (put (hasheq 'version 1 'scenes (reverse scenes))
          'id id 'title title 'date date 'program program
          'look (and look (if (symbol? look) (symbol->string look) look))
          'format (and (or width height fps) (put (hasheq) 'width width 'height height 'fps fps))
          'voices voices
          'target (and (or target tolerance) (put (hasheq) 'seconds target 'tolerance tolerance))
          'pacing (and max-scene (hasheq 'max_scene_seconds max-scene))
          'chapters (and (pair? chapters) (reverse chapters))
          'assets (and (positive? (hash-count assets))
                       (for/hasheq ([(k v) (in-hash assets)]) (values (string->symbol k) v)))
          'root root)))
  (when (path? src)
    (define-values (dir _name _dir?) (split-path src))
    (when (path? dir) (hash-set! roots sb dir)))
  sb)

;; (storyboard #:id … #:title … #:date … 素材、章节、画面 …) → 分镜 jsexpr。
;; 写成宏只为记下源文件所在目录：素材的相对路径默认按它解析。
(define-syntax (storyboard stx)
  (syntax-case stx ()
    [(_ arg ...)
     #'(storyboard* #:source-file (variable-reference->module-source (#%variable-reference)) arg ...)]
    [_ (identifier? stx) #'storyboard*]))

;; 分镜所在的目录（storyboard 写在哪个 .rkt 里）；不知道时为 #f。
(define (storyboard-root sb)
  (and (hash? sb) (hash-ref roots sb #f)))

;; 分镜值、分镜文件路径 → jsexpr。
(define (storyboard->jsexpr sb)
  (cond [(hash? sb) sb]
        [(path-string? sb) (call-with-input-file sb read-json)]
        [else (fail 'storyboard->jsexpr "应当是分镜（storyboard 的结果）或分镜文件路径，实际是 ~e" sb)]))

;; 写出分镜 JSON：dest 是文件路径或输出端口（默认标准输出）。
;; #:root #t 时写进素材根目录的绝对路径（文件不放在 .rkt 旁边时用），也可以直接给一个目录。
(define (write-storyboard sb [dest (current-output-port)] #:root [root #f])
  (define j (storyboard->jsexpr sb))
  (define out
    (cond [(not root) j]
          [(eq? root #t) (hash-set j 'root (dir-string (or (storyboard-root sb) (current-directory))))]
          [else (hash-set j 'root (dir-string root))]))
  (define (emit p) (write-json out p #:indent 2) (newline p))
  (if (output-port? dest)
      (emit dest)
      (call-with-output-file dest emit #:exists 'truncate/replace)))

;; ───────────────────────────── 测试 ─────────────────────────────

(module+ test
  (require rackunit)

  (define img (image 'img-1 "a.jpg" #:credit "共同社"))
  (define sb
    (storyboard #:id "t" #:title "测试" #:date "2026-12-16" #:target 600 #:max-scene-seconds 15
                #:voices (hash "anchor" "zf_001")
      (chapter "片头")
      (opening #:program "晨间简报" (say "本节目由人工智能生成。"))
      (story #:id 'lead #:motion 'pan-left #:transition 'dissolve #:title "标题" #:place #f #:image img
        (say "一。")
        (step)
        (say "二。" #:refs 'A05)
        (say "三。" #:voice 'quote #:pause 1/2))
      (list (scene 'brief-list #:items (list (obj #:text "甲" #:place #f) (obj #:text "乙"))
              (list (say "甲。") (say "乙。" #:step 2)))
            #f
            (void))
      (chapter "结束")
      (outro #:text "感谢收看" #:min-seconds 6 #:reserve #f
        (say "本节目由人工智能生成，感谢收看。"))))
  (define scenes (hash-ref sb 'scenes))

  (test-case "顶层字段"
    (check-equal? (hash-ref sb 'version) 1)
    (check-equal? (hash-ref sb 'target) (hasheq 'seconds 600))
    (check-equal? (hash-ref sb 'pacing) (hasheq 'max_scene_seconds 15))
    (check-equal? (hash-ref sb 'voices) (hasheq 'anchor "zf_001"))
    (check-false (hash-has-key? sb 'program))
    (check-false (hash-has-key? sb 'look))
    (check-false (hash-has-key? sb 'root))
    (check-equal? (hash-ref (storyboard #:id "x" #:look 'diorama (outro #:text "完" (say "完。"))) 'look)
                  "diorama"))

  (test-case "编号、章节与素材"
    (check-equal? (map (λ (s) (hash-ref s 'id)) scenes) '("s01" "lead" "s03" "s04"))
    (check-equal? (hash-ref sb 'chapters)
                  (list (hasheq 'title "片头" 'start "s01") (hasheq 'title "结束" 'start "s04")))
    (check-equal? (hash-ref sb 'assets)
                  (hasheq 'img-1 (hasheq 'kind "image" 'file "a.jpg" 'credit "共同社"))))

  (test-case "画面：数据、步数、逐句"
    (define s (list-ref scenes 1))
    (check-equal? (hash-ref s 'template) "story")
    (check-equal? (hash-ref s 'data) (hasheq 'title "标题" 'image "img-1"))
    (check-equal? (hash-ref s 'steps) 2)
    (check-equal? (hash-ref s 'motion) "pan-left")
    (check-equal? (hash-ref s 'transition) "dissolve")
    (check-equal? (hash-ref s 'lines)
                  (list (hasheq 'voice "anchor" 'text "一。")
                        (hasheq 'voice "anchor" 'text "二。" 'step 2 'refs '("A05"))
                        (hasheq 'voice "quote" 'text "三。" 'step 2 'pause 0.5)))
    (define b (list-ref scenes 2))
    (check-equal? (hash-ref b 'data) (hasheq 'items (list (hasheq 'text "甲") (hasheq 'text "乙"))))
    (check-equal? (hash-ref b 'steps) 2)
    (define o (list-ref scenes 3))
    (check-false (hash-has-key? o 'steps))
    (check-false (hash-has-key? o 'reserve))
    (check-equal? (hash-ref o 'min_seconds) 6))

  (test-case "显式步数、往回走的步号照写，交给 zz 报错"
    (define s (story #:steps 3 #:title "x" (say "一" #:step 2) (say "二" #:step 1)))
    (check-equal? (scn-steps s) 3)
    (check-equal? (map (λ (l) (hash-ref l 'step #f)) (scn-lines s)) '(2 1)))

  (test-case "#:data 与关键字合并，关键字优先；- 变 _"
    (define s (scene "chart" #:data (hash "chart" "c1" 'x 1) #:x 2 #:foo-bar #t))
    (check-equal? (scene-data s) (hasheq 'chart "c1" 'x 2 'foo_bar #t)))

  (test-case "源文件目录"
    (check-true (path? (storyboard-root sb)))
    (check-false (storyboard-root (storyboard* (opening (say "x")))))
    (define o (open-output-string))
    (write-storyboard sb o #:root "/tmp/x/")
    (check-equal? (hash-ref (string->jsexpr (get-output-string o)) 'root) "/tmp/x"))

  (test-case "素材值与 make-chart 结果"
    (define c (result->asset (hasheq 'ok #t 'id "chart-1"
                                     'asset (hasheq 'kind "chart" 'type "bar" 'points '()))))
    (define s (storyboard* (chart #:chart c (say "x"))))
    (check-equal? (hash-ref (hash-ref s 'assets) 'chart-1)
                  (hasheq 'kind "chart" 'type "bar" 'points '()))
    (define found (image 'f (hasheq 'file "/a/b.jpg" 'url "u" 'entropy 7.1 'credit "共同社")))
    (check-equal? (asset-json found) (hasheq 'kind "image" 'file "/a/b.jpg" 'url "u" 'credit "共同社")))

  (test-case "写错时尽早报中文错误"
    (check-exn #rx"数据字段要写成关键字" (λ () (story "标题")))
    (check-exn #rx"两份不同的内容"
               (λ () (storyboard (image 'x "a.jpg" #:credit "甲") (image 'x "b.jpg" #:credit "甲"))))
    (check-exn #rx"后面没有画面" (λ () (storyboard (opening (say "x")) (chapter "孤章"))))
    (check-exn #rx"要放在画面里" (λ () (storyboard (say "x"))))
    (check-exn #rx"只接受关键字" (λ () (obj "x")))
    (check-exn #rx"写不成 JSON" (λ () (->jsexpr (list +inf.0))))))
