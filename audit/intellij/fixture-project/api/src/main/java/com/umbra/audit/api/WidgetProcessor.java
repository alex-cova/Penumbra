package com.umbra.audit.api;

public interface WidgetProcessor {
    Widget apply/*CARET:processor-apply*/(Widget input);

    default Widget applyTwice(Widget input) {
        return apply(apply(input));
    }
}
