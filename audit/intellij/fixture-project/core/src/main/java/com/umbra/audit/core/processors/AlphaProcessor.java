package com.umbra.audit.core.processors;

import com.umbra.audit.api.Widget;
import com.umbra.audit.api.WidgetProcessor;

public final class AlphaProcessor implements WidgetProcessor {
    @Override
    public Widget apply/*CARET:alpha-apply*/(Widget input) {
        return new Widget(input.id() + "-alpha", input.label(), input.weight() + 1);
    }
}
