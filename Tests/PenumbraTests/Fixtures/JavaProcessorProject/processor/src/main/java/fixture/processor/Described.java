package fixture.processor;

import java.lang.annotation.ElementType;
import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;
import java.lang.annotation.Target;

/** Generates {@code XDescription}, with a {@code text()} method, next to the annotated class {@code X}. */
@Retention(RetentionPolicy.SOURCE)
@Target(ElementType.TYPE)
public @interface Described {
}
