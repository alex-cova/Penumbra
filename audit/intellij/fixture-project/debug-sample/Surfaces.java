
public class Surfaces {
    static int counter;

    static int twice(int n) {
        return n * 2;
    }

    static int label(int n) {
        return n + 1;
    }

    public static void main(String[] args) throws Exception {
        counter = 1; // FIELD
        int a = twice(label(3)); // CALLS
        try {
            throw new IllegalStateException("handled"); // THROW
        } catch (IllegalStateException e) {
            System.out.println(e.getMessage());
        }
        Thread.sleep(30000);
    }
}
