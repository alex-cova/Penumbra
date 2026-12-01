package com.umbra.audit.core.processors;

import com.umbra.audit.api.Widget;
import com.umbra.audit.api.WidgetProcessor;

public final class GammaProcessor implements WidgetProcessor {
    @Override
    public Widget apply/*CARET:gamma-apply*/(Widget input) {
        return new Widget(input.id() + "-gamma", input.label(), input.weight() + 1);
    }
}
