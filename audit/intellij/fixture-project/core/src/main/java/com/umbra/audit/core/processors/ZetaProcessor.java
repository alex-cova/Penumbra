package com.umbra.audit.core.processors;

import com.umbra.audit.api.Widget;
import com.umbra.audit.api.WidgetProcessor;

public final class ZetaProcessor implements WidgetProcessor {
    @Override
    public Widget apply/*CARET:zeta-apply*/(Widget input) {
        return new Widget(input.id() + "-zeta", input.label(), input.weight() + 1);
    }
}
