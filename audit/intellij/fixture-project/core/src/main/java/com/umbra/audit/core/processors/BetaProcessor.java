package com.umbra.audit.core.processors;

import com.umbra.audit.api.Widget;
import com.umbra.audit.api.WidgetProcessor;

public final class BetaProcessor implements WidgetProcessor {
    @Override
    public Widget apply/*CARET:beta-apply*/(Widget input) {
        return new Widget(input.id() + "-beta", input.label(), input.weight() + 1);
    }
}
