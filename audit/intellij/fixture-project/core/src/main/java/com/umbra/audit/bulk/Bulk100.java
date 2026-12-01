package com.umbra.audit.bulk;

import com.umbra.audit.api.Widget;

public final class Bulk100 {
    private final Widget widget;

    public Bulk100(Widget widget) {
        this.widget = widget;
    }

    public Widget widget() {
        return widget;
    }

    public int weight() {
        return 100;
    }
}
