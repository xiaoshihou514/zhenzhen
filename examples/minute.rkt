#lang racket/base
;; 一分钟样片：与手写的 minute.json 内容相同，用真真的分镜语言写成。
;;
;;   racket examples/minute.rkt                      输出分镜 JSON
;;   racket examples/minute.rkt validate             校验
;;   racket examples/minute.rkt check-speech         逐句检查播音稿
;;   racket examples/minute.rkt preview s03 --out out/minute/preview
;;   racket examples/minute.rkt render out/minute --draft
;;
;; 远程运行：scripts/remote run examples/minute.rkt validate
(require zhenzhen)
(provide minute)

;; 素材：相对路径按本文件所在目录解析。画面里直接用这些值，分镜会自动收进 assets。
(define front (image 'img-front "assets/frontpage.jpg" #:credit "示例图片"))
(define harbour (image 'img-harbour "assets/harbour.jpg" #:credit "示例图片"))
(define small (image 'img-small "assets/small.jpg" #:credit "示例图片"))

(define minute
  (storyboard #:id "minute" #:title "東亞視界 · 一分钟样片" #:date "2026-12-16"
              #:program "一分钟样片"
              #:target 60 #:tolerance 0.25 #:max-scene-seconds 15

    (chapter "片头")
    (opening #:program "一分钟样片" #:subtitle "真真端到端测试"
      (say "各位观众好，这里是东亚视界一分钟样片。")
      (say "本节目由人工智能生成，画面与配音都由程序合成。"))

    (chapter "画面演示")
    (front-page #:item 'demo #:page front #:caption "本期头版"
      (say "先看本期头版，底图会缓缓推近。"))

    (story #:item 'demo #:title "整幅配图与字幕条" #:place "示例"
           #:image harbour #:images (list (obj #:image small))
      (say "配图铺满画面，下方字幕条写着标题和地点。")
      (step)
      (say "图片太小时，用它模糊放大作底，原图居中。"))

    (figures #:title "成片的两项指标" #:source "视频版需求" #:priority 1
             #:items (list (obj #:value "25帧" #:label "每秒画面" #:evidence "25 帧")
                           (obj #:value "18字" #:label "每条字幕上限" #:evidence "每条不超过 18 个字"))
      (say "成片每秒25帧。" #:refs '(req))
      (step)
      (say "每条字幕不超过18个字，在标点处断开。" #:refs '(req)))

    (quote-card #:text "画面与配音里的事实只能来自当期报纸和读过的原文。"
                #:speaker "需求稿" #:media "视频版需求"
                #:evidence "画面与配音里的事实只能来自当期报纸和读过的原文"
      (say "需求稿对事实来源有明确的要求：")
      (say "画面与配音里的事实只能来自当期报纸和读过的原文。" #:voice 'quote #:refs '(req)))

    (chapter "要点")
    (brief-list #:title "要点"
                #:items (list (obj #:text "片头片尾注明人工智能生成")
                              (obj #:text "字幕偏差不超过0.3秒")
                              (obj #:text "远端不可用时保留分镜"))
      (say "最后是三条要点。片头片尾都要注明由人工智能生成。")
      (step)
      (say "字幕与语音的偏差不超过0.3秒。" #:refs '(req))
      (step)
      (say "配音没有做完时，不出成片，保留分镜。"))

    (chapter "结束")
    (outro #:text "感谢收看" #:notes '("本片是真真的端到端测试样片" "图片均为示例图片")
      (say "以上是一分钟样片。本节目由人工智能生成，感谢收看。"))))

(module+ main
  (storyboard-main minute))
