package com.umbra.audit.core.complete;

import com.umbra.audit.api.Widget;

public final class CompletionSite {
    public void members(Widget widget) {
        widget./*CARET:members*/
    }

    public Widget pick(Widget widget, String name) {
        return /*CARET:expected*/;
    }

    public void autoImport() {
        Box/*CARET:autoimport*/
    }

    public void postfix(boolean ready) {
        ready.if/*CARET:postfix*/
    }

    public void live() {
        sout/*CARET:live*/
    }

    public void second(Widget widget) {
        widget./*CARET:second*/
    }
}
