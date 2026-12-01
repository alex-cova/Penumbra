package com.umbra.audit.core.shadow;

import com.umbra.audit.api.Widget;

public final class Overloads {
    public String name(String value) { return value; }
    public String name(int value) { return Integer.toString(value); }
    public String name(Widget widget) { return widget.id(); }
}
