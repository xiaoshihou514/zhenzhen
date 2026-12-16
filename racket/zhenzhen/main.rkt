#lang racket/base
;; 真真的 Racket 绑定：(require zhenzhen)
;;   dsl.rkt  分镜语言：storyboard、画面、say、step、chapter、素材
;;   zz.rkt   调用 zz 的各命令：validate、check-speech、preview、render……
;;   cli.rkt  storyboard-main：让分镜程序带上 validate、preview、render 等子命令
;; 使用说明见 skills/zhenzhen/SKILL.md。
(require "dsl.rkt" "zz.rkt" "cli.rkt")
(provide (all-from-out "dsl.rkt" "zz.rkt" "cli.rkt"))
