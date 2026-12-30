package fixture.app.lombok;

import java.util.ArrayList;
import java.util.List;
import lombok.AccessLevel;
import lombok.AllArgsConstructor;
import lombok.Getter;
import lombok.NoArgsConstructor;
import lombok.RequiredArgsConstructor;
import lombok.Setter;
import lombok.SneakyThrows;
import lombok.experimental.Accessors;
import lombok.experimental.Delegate;
import lombok.experimental.FieldNameConstants;
import lombok.extern.slf4j.Slf4j;
import lombok.val;

@Slf4j
@RequiredArgsConstructor
public class Service {
    private final Person owner;

    @Getter(lazy = true)
    private final String summary = describe();

    @Delegate
    private final List<String> names = new ArrayList<>();

    @SneakyThrows
    public void run() {
        val total = owner.getAge() + 1;
        var active = owner.isActive();
        owner.setAge(total);
        log.info("{} {} {}", owner.getName(), active, getSummary());
        add(owner.getName());
        int size = size();
        log.debug("{}", size);
    }

    private String describe() {
        return owner.toString();
    }

    @Getter
    @Setter
    @Accessors(fluent = true, chain = true)
    public static class Fluent {
        private String title;
        private int width;
    }

    @FieldNameConstants
    @NoArgsConstructor(access = AccessLevel.PROTECTED)
    @AllArgsConstructor
    public static class Named {
        private String first;
        private String last;
    }

    public static String fields() {
        return new Fluent().title("t").width(2).title() + Named.Fields.first + new Named("a", "b").hashCode();
    }
}
