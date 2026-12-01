package com.umbra.audit.core.shadow;

/** Unrelated to WidgetProcessor.apply. */
public final class ApplyShadow {
    public int apply/*CARET:shadow-apply*/(int value) {
        return value + 1;
    }

    public String note() {
        // apply the widget carefully
        return "apply";
    }
}
