#lang racket/base
;; racket -l zhenzhen/catalog：打印画面模板目录（Markdown，来自 zz catalog）。
(require "zz.rkt")

(module+ main
  (display (catalog-markdown)))
